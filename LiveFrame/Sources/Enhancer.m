#import "Enhancer.h"
#import <VideoToolbox/VideoToolbox.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>

static NSError *LPErr(NSString *msg) {
    return [NSError errorWithDomain:@"LPEnhancer" code:1 userInfo:@{NSLocalizedDescriptionKey: msg}];
}

static CVPixelBufferPoolRef LPPool(NSDictionary *attrs, NSInteger w, NSInteger h, OSType fmt) {
    NSMutableDictionary *a = attrs ? [attrs mutableCopy] : [NSMutableDictionary dictionary];
    a[(id)kCVPixelBufferWidthKey] = @(w);
    a[(id)kCVPixelBufferHeightKey] = @(h);
    if (fmt) a[(id)kCVPixelBufferPixelFormatTypeKey] = @(fmt);
    if (!a[(id)kCVPixelBufferIOSurfacePropertiesKey]) a[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    a[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
    CVPixelBufferPoolRef pool = NULL;
    CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)a, &pool);
    return pool;
}

static CVPixelBufferRef LPNew(CVPixelBufferPoolRef pool) {
    CVPixelBufferRef b = NULL;
    if (pool) CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &b);
    return b;   // +1，调用方负责释放
}

// 单帧轨道无法从相邻时间戳推断帧长，需要显式写入 1/60 秒。
static BOOL LPAppendSingleFrame60(AVAssetWriterInput *input, CVPixelBufferRef image) {
    CMVideoFormatDescriptionRef format = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(NULL, image, &format) != noErr) return NO;
    CMSampleTimingInfo timing = { CMTimeMake(1, 60), kCMTimeZero, kCMTimeInvalid };
    CMSampleBufferRef sample = NULL;
    OSStatus status = CMSampleBufferCreateReadyWithImageBuffer(NULL, image, format, &timing, &sample);
    CFRelease(format);
    if (status != noErr) return NO;
    BOOL ok = [input appendSampleBuffer:sample];
    CFRelease(sample);
    return ok;
}

/// 一帧：像素 + 相对片段开头的时间
@interface LPFrame : NSObject
@property (nonatomic) CVPixelBufferRef buf;
@property (nonatomic) double t;
@end
@implementation LPFrame
- (void)dealloc { if (_buf) CVPixelBufferRelease(_buf); }
- (void)setBuf:(CVPixelBufferRef)b { if (b) CVPixelBufferRetain(b); if (_buf) CVPixelBufferRelease(_buf); _buf = b; }
@end

static NSArray<VTFrameProcessorFrame *> *LPInterpolateBatch(
    VTFrameProcessor *processor, CVPixelBufferPoolRef pool, LPFrame *prev, LPFrame *cur,
    NSInteger first, NSInteger count, VTFrameRateConversionParametersSubmissionMode mode, NSError **error) {
    VTFrameProcessorFrame *a = [[VTFrameProcessorFrame alloc] initWithBuffer:prev.buf presentationTimeStamp:CMTimeMakeWithSeconds(prev.t, 600000)];
    VTFrameProcessorFrame *b = [[VTFrameProcessorFrame alloc] initWithBuffer:cur.buf presentationTimeStamp:CMTimeMakeWithSeconds(cur.t, 600000)];
    NSMutableArray *phases = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray *frames = [NSMutableArray arrayWithCapacity:count];
    for (NSInteger i = first; i < first + count; i++) {
        CVPixelBufferRef buf = LPNew(pool);
        if (!buf) { *error = LPErr(@"无法分配补帧缓冲区"); return nil; }
        [frames addObject:[[VTFrameProcessorFrame alloc] initWithBuffer:buf presentationTimeStamp:CMTimeMake(i, 60)]];
        CVPixelBufferRelease(buf);
        [phases addObject:@((i / 60.0 - prev.t) / (cur.t - prev.t))];
    }
    VTFrameRateConversionParameters *params = [[VTFrameRateConversionParameters alloc] initWithSourceFrame:a
        nextFrame:b opticalFlow:nil interpolationPhase:phases submissionMode:mode destinationFrames:frames];
    return params && [processor processWithParameters:params error:error] ? frames : nil;
}

@implementation LPEnhancer

+ (BOOL)superResSupportedForWidth:(NSInteger)w height:(NSInteger)h {
    if (!VTSuperResolutionScalerConfiguration.isSupported) return NO;
    return (w <= 1920 && h <= 1080) || (h <= 1920 && w <= 1080);
}

+ (BOOL)enhanceAsset:(AVAsset *)asset start:(double)start end:(double)end
            superRes:(BOOL)superRes fps60:(BOOL)fps60 look:(BOOL)look hevc:(BOOL)hevc
              outURL:(NSURL *)outURL progress:(void (^)(double, NSString *))progress
        shouldCancel:(BOOL (^)(void))shouldCancel error:(NSError **)error {
    #define FAIL(msg) do { if (error) *error = LPErr(msg); return NO; } while (0)
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!track) FAIL(@"视频里没有画面");
    NSInteger w = (NSInteger)round(track.naturalSize.width), h = (NSInteger)round(track.naturalSize.height);
    double srcFps = track.nominalFrameRate > 0 ? track.nominalFrameRate : 24;
    double len = end - start;
    NSInteger expected = MAX(1, (NSInteger)llround(len * srcFps));
    NSInteger totalOut = fps60 ? MAX(1, (NSInteger)llround(len * 60)) : expected;

    // ---------- 超分准备 ----------
    VTFrameProcessor *srProc = nil;
    VTSuperResolutionScalerConfiguration *srCfg = nil;
    BOOL rotate = NO;
    CVPixelBufferPoolRef srInPool = NULL, srOutPool = NULL, rotInPool = NULL, rotBackPool = NULL;
    VTPixelRotationSessionRef rotCW = NULL, rotCCW = NULL;
    NSInteger outW = w, outH = h;
    if (superRes) {
        if (!VTSuperResolutionScalerConfiguration.isSupported) FAIL(@"这台 Mac 不支持苹果超分");
        NSInteger sw = w, sh = h;
        if (!(w <= 1920 && h <= 1080)) {
            if (h <= 1920 && w <= 1080) { rotate = YES; sw = h; sh = w; }
            else FAIL(([NSString stringWithFormat:@"视频 %ld×%ld 太大，苹果超分最多支持 1920×1080", (long)w, (long)h]));
        }
        srCfg = [[VTSuperResolutionScalerConfiguration alloc] initWithFrameWidth:sw frameHeight:sh scaleFactor:4
                    inputType:VTSuperResolutionScalerConfigurationInputTypeVideo usePrecomputedFlow:NO
                    qualityPrioritization:VTSuperResolutionScalerConfigurationQualityPrioritizationNormal
                    revision:VTSuperResolutionScalerConfiguration.defaultRevision];
        if (!srCfg) FAIL(@"苹果超分不支持这个尺寸");
        if (srCfg.configurationModelStatus != VTSuperResolutionScalerConfigurationModelStatusReady) {
            progress(0, @"首次使用：下载苹果超分模型…");
            __block NSError *derr = nil;
            for (int attempt = 0; attempt < 2; attempt++) {   // 第一次偶尔会失败，重试一次
                dispatch_semaphore_t s = dispatch_semaphore_create(0);
                [srCfg downloadConfigurationModelWithCompletionHandler:^(NSError *e) { derr = e; dispatch_semaphore_signal(s); }];
                dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER);
                if (!derr) break;
            }
            if (derr) FAIL(([NSString stringWithFormat:@"苹果超分模型下载失败：%@", derr.localizedDescription]));
        }
        srProc = [VTFrameProcessor new];
        NSError *e = nil;
        if (![srProc startSessionWithConfiguration:srCfg error:&e]) FAIL(([NSString stringWithFormat:@"超分启动失败：%@", e.localizedDescription]));
        OSType f = [srCfg.frameSupportedPixelFormats.firstObject unsignedIntValue];
        srInPool = LPPool(srCfg.sourcePixelBufferAttributes, sw, sh, f);
        srOutPool = LPPool(srCfg.destinationPixelBufferAttributes, sw * 4, sh * 4, f);
        if (rotate) {
            VTPixelRotationSessionCreate(NULL, &rotCW);
            VTSessionSetProperty(rotCW, kVTPixelRotationPropertyKey_Rotation, kVTRotation_CW90);
            VTPixelRotationSessionCreate(NULL, &rotCCW);
            VTSessionSetProperty(rotCCW, kVTPixelRotationPropertyKey_Rotation, kVTRotation_CCW90);
            rotInPool = LPPool(nil, w, h, f);
            rotBackPool = LPPool(nil, w * 4, h * 4, f);
        }
        outW = w * 2; outH = h * 2;   // 超分 ×4 后再缩到 ×2（2K 左右，接近 iPhone 实况）
    }

    // ---------- 补帧准备 ----------
    VTFrameProcessor *frcProc = nil;
    VTFrameRateConversionConfiguration *frcCfg = nil;
    OSType workFmt = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CVPixelBufferPoolRef frcDstPool = NULL;
    if (fps60) {
        if (!VTFrameRateConversionConfiguration.isSupported) FAIL(@"这台 Mac 不支持苹果补帧");
        frcCfg = [[VTFrameRateConversionConfiguration alloc] initWithFrameWidth:outW frameHeight:outH usePrecomputedFlow:NO
                    qualityPrioritization:VTFrameRateConversionConfigurationQualityPrioritizationNormal
                    revision:VTFrameRateConversionConfiguration.defaultRevision];
        if (!frcCfg) FAIL(@"苹果补帧不支持这个尺寸");
        frcProc = [VTFrameProcessor new];
        NSError *e = nil;
        if (![frcProc startSessionWithConfiguration:frcCfg error:&e]) FAIL(([NSString stringWithFormat:@"补帧启动失败：%@", e.localizedDescription]));
        workFmt = [frcCfg.frameSupportedPixelFormats.firstObject unsignedIntValue];
        frcDstPool = LPPool(frcCfg.destinationPixelBufferAttributes, outW, outH, workFmt);
    }
    CVPixelBufferPoolRef workPool = LPPool(frcCfg ? frcCfg.sourcePixelBufferAttributes : nil, outW, outH, workFmt);
    VTPixelTransferSessionRef xfer = NULL;
    VTPixelTransferSessionCreate(NULL, &xfer);
    VTSessionSetProperty(xfer, kVTPixelTransferPropertyKey_DownsamplingMode, kVTDownsamplingMode_Average);

    // ---------- 质感（Core Image） ----------
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    CIContext *ci = dev ? [CIContext contextWithMTLDevice:dev] : [CIContext context];
    CVPixelBufferPoolRef lookPool = look ? LPPool(nil, outW, outH, kCVPixelFormatType_32BGRA) : NULL;
    CVPixelBufferPoolRef lookInPool = look ? LPPool(nil, outW, outH, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) : NULL;
    __block NSUInteger frameNo = 0;
    // 质感：颜色 → 伽马 → 微暖 → 锐化 → 加颗粒
    CVPixelBufferRef (^applyLook)(CVPixelBufferRef) = ^CVPixelBufferRef(CVPixelBufferRef src) {
        // 超分 / 补帧输出的是不带颜色标记的半浮点 RGB，Core Image 会把它当成线性光，
        // 等于多套一次伽马 → 整体发白、高光爆掉。先用 VT 转成标好 Rec.709 的视频格式再处理
        CVPixelBufferRef yuv = LPNew(lookInPool);
        VTPixelTransferSessionTransferImage(xfer, src, yuv);
        CVBufferSetAttachment(yuv, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(yuv, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(yuv, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CIImage *base = [CIImage imageWithCVPixelBuffer:yuv];
        CVPixelBufferRelease(yuv);   // CIImage 自己持有
        CGRect ext = base.extent;
        // 所有调整都在伽马空间里做（Core Image 默认是线性光，在那里加对比会把暗部 / 头发压成死黑）
        CIImage *img = [base imageByApplyingFilter:@"CILinearToSRGBToneCurve"];
        img = [img imageByApplyingFilter:@"CIColorControls" withInputParameters:@{@"inputContrast": @1.04, @"inputSaturation": @1.06}];
        img = [img imageByApplyingFilter:@"CIColorMatrix" withInputParameters:@{      // 微暖
            @"inputRVector": [CIVector vectorWithX:1.012 Y:0 Z:0 W:0],
            @"inputBVector": [CIVector vectorWithX:0 Y:0 Z:0.988 W:0]}];
        img = [img imageByApplyingFilter:@"CIUnsharpMask" withInputParameters:@{@"inputRadius": @1.6, @"inputIntensity": @0.35}];
        // 细颗粒：用系统的 CIDither（CIRandomGenerator 叠加会出现稀疏的亮色噪点）。
        // 它的噪点图案是固定的，每帧把画面平移一点再移回来，颗粒就会像胶片一样每帧变化
        CGFloat ox = (CGFloat)((frameNo * 7919) % 509), oy = (CGFloat)((frameNo * 104729) % 509);
        img = [[img imageByApplyingTransform:CGAffineTransformMakeTranslation(ox, oy)]
                  imageByApplyingFilter:@"CIDither" withInputParameters:@{@"inputIntensity": @0.06}];
        img = [[img imageByApplyingTransform:CGAffineTransformMakeTranslation(-ox, -oy)] imageByCroppingToRect:ext];
        img = [img imageByApplyingFilter:@"CISRGBToneCurveToLinear"];
        frameNo++;
        CVPixelBufferRef out = LPNew(lookPool);
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709);
        [ci render:img toCVPixelBuffer:out bounds:ext colorSpace:cs];
        CGColorSpaceRelease(cs);
        // 标明这是 Rec.709 的 RGB，后面转回视频格式时 VT 才不会猜错
        CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        return out;
    };

    // ---------- 写出 ----------
    [[NSFileManager defaultManager] removeItemAtURL:outURL error:nil];
    NSError *we = nil;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:outURL fileType:AVFileTypeQuickTimeMovie error:&we];
    if (!writer) FAIL(we.localizedDescription);
    double outFps = fps60 ? 60 : srcFps;
    // 直接是成品：HEVC 同画质大约只要 H.264 一半的码率
    long bitrate = MAX(6000000L, (long)(outW * outH * outFps * (hevc ? 0.07 : 0.14)));
    AVAssetWriterInput *vin = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{
        AVVideoCodecKey: hevc ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264, AVVideoWidthKey: @(outW), AVVideoHeightKey: @(outH),
        AVVideoCompressionPropertiesKey: @{AVVideoAverageBitRateKey: @(bitrate), AVVideoExpectedSourceFrameRateKey: @(outFps)}}];
    vin.expectsMediaDataInRealTime = NO;
    if (fps60) vin.mediaTimeScale = 6000;
    CGAffineTransform transform = track.preferredTransform;
    if (superRes) { transform.tx *= 2; transform.ty *= 2; }
    vin.transform = transform;
    BOOL singleFrame60 = fps60 && totalOut == 1;
    AVAssetWriterInputPixelBufferAdaptor *ad = singleFrame60 ? nil :
        [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:vin sourcePixelBufferAttributes:nil];
    [writer addInput:vin];
    if (![writer startWriting]) FAIL(writer.error.localizedDescription);
    [writer startSessionAtSourceTime:kCMTimeZero];
    CVPixelBufferPoolRef encPool = LPPool(nil, outW, outH, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    int32_t timescale = 6000;
    __block NSInteger written = 0;
    __block BOOL loopCancelled = NO;
    __block NSString *loopFail = nil;
    BOOL (^emit)(CVPixelBufferRef, double) = ^BOOL(CVPixelBufferRef px, double t) {
        while (writer.status == AVAssetWriterStatusWriting && !vin.readyForMoreMediaData) {
            if (shouldCancel && shouldCancel()) { loopCancelled = YES; return NO; }
            [NSThread sleepForTimeInterval:0.002];
        }
        if (shouldCancel && shouldCancel()) { loopCancelled = YES; return NO; }
        if (writer.status != AVAssetWriterStatusWriting) {
            loopFail = writer.error.localizedDescription ?: @"视频写入已停止";
            return NO;
        }
        CVPixelBufferRef lookBuf = look ? applyLook(px) : NULL;
        CVPixelBufferRef enc = LPNew(encPool);
        BOOL ok = enc && VTPixelTransferSessionTransferImage(xfer, lookBuf ?: px, enc) == noErr;
        if (ok) ok = singleFrame60 ? LPAppendSingleFrame60(vin, enc) :
            [ad appendPixelBuffer:enc withPresentationTime:CMTimeMakeWithSeconds(t, timescale)];
        if (enc) CVPixelBufferRelease(enc);
        if (lookBuf) CVPixelBufferRelease(lookBuf);
        if (!ok) { loopFail = writer.error.localizedDescription ?: @"写入视频帧失败"; return NO; }
        written++;
        return YES;
    };

    // 释放会话和缓冲池（正常结束、取消都要走这里，否则每次取消都会漏掉几百 MB）
    void (^releaseAll)(void) = ^{
        if (rotCW) { VTPixelRotationSessionInvalidate(rotCW); CFRelease(rotCW); }
        if (rotCCW) { VTPixelRotationSessionInvalidate(rotCCW); CFRelease(rotCCW); }
        VTPixelTransferSessionInvalidate(xfer); CFRelease(xfer);
        CVPixelBufferPoolRef pools[] = {srInPool, srOutPool, rotInPool, rotBackPool, frcDstPool, workPool, lookPool, lookInPool, encPool};
        for (int i = 0; i < 9; i++) if (pools[i]) CVPixelBufferPoolRelease(pools[i]);
    };

    // ---------- 读源 ----------
    NSError *re = nil;
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&re];
    if (!reader) FAIL(re.localizedDescription);
    reader.timeRange = CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(start, 6000), CMTimeMakeWithSeconds(end, 6000));
    AVAssetReaderTrackOutput *rout = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:@{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), (id)kCVPixelBufferIOSurfacePropertiesKey: @{}}];
    rout.alwaysCopiesSampleData = NO;
    [reader addOutput:rout];
    if (![reader startReading]) FAIL(reader.error.localizedDescription ?: @"读不了视频");

    LPFrame *prev = nil;                 // 上一帧（已超分、已是工作格式）
    VTFrameProcessorFrame *srPrevIn = nil, *srPrevOut = nil;
    NSInteger nextOut = 0;               // 60 帧模式下，下一个要输出的帧序号（时间 = n/60）
    double lastInterpolationEnd = -1;
    NSInteger read = 0;
    CMSampleBufferRef sb;
    // 循环里在 @autoreleasepool 内：不能直接 return（池子一清，错误对象就被释放，调用方会崩）。
    // 只记下原因然后 break，出了循环再报
    #define LOOPFAIL(msg) { loopFail = (msg); break; }
    while (!loopFail && !loopCancelled && (sb = [rout copyNextSampleBuffer])) {
        @autoreleasepool {
            if (shouldCancel && shouldCancel()) { loopCancelled = YES; CFRelease(sb); break; }
            CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
            double t = MAX(0, CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) - start);
            if (!pb) { CFRelease(sb); continue; }
            CVPixelBufferRef work = LPNew(workPool);
            if (superRes) {
                // 1) 转成超分要的格式（竖版先旋转 90°）
                CVPixelBufferRef srIn = LPNew(srInPool);
                if (rotate) {
                    CVPixelBufferRef r = LPNew(rotInPool);            // 原尺寸、超分要的像素格式
                    VTPixelTransferSessionTransferImage(xfer, pb, r);
                    OSStatus rs = VTPixelRotationSessionRotateImage(rotCW, r, srIn);
                    CVPixelBufferRelease(r);
                    if (rs != noErr) { CVPixelBufferRelease(srIn); CVPixelBufferRelease(work); CFRelease(sb); LOOPFAIL(@"竖版旋转失败"); }
                } else {
                    VTPixelTransferSessionTransferImage(xfer, pb, srIn);
                }
                CVPixelBufferRef srOut = LPNew(srOutPool);
                CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
                VTFrameProcessorFrame *fi = [[VTFrameProcessorFrame alloc] initWithBuffer:srIn presentationTimeStamp:pts];
                VTFrameProcessorFrame *fo = [[VTFrameProcessorFrame alloc] initWithBuffer:srOut presentationTimeStamp:pts];
                CVPixelBufferRelease(srIn); CVPixelBufferRelease(srOut);
                VTSuperResolutionScalerParameters *p = [[VTSuperResolutionScalerParameters alloc] initWithSourceFrame:fi
                        previousFrame:srPrevIn previousOutputFrame:srPrevOut opticalFlow:nil
                        submissionMode:VTSuperResolutionScalerParametersSubmissionModeSequential destinationFrame:fo];
                NSError *pe = nil;
                if (!p || ![srProc processWithParameters:p error:&pe]) {
                    CFRelease(sb); CVPixelBufferRelease(work);
                    LOOPFAIL(([NSString stringWithFormat:@"超分失败：%@", pe.localizedDescription ?: @"参数无效"]));
                }
                srPrevIn = fi; srPrevOut = fo;
                // 2) ×4 结果（竖版转回来）缩到 ×2 的工作尺寸
                if (rotate) {
                    CVPixelBufferRef back = LPNew(rotBackPool);
                    VTPixelRotationSessionRotateImage(rotCCW, fo.buffer, back);
                    VTPixelTransferSessionTransferImage(xfer, back, work);
                    CVPixelBufferRelease(back);
                } else {
                    VTPixelTransferSessionTransferImage(xfer, fo.buffer, work);
                }
            } else {
                VTPixelTransferSessionTransferImage(xfer, pb, work);
            }
            CFRelease(sb);
            LPFrame *cur = [LPFrame new]; cur.buf = work; cur.t = t; CVPixelBufferRelease(work);
            read++;
            progress(MIN(0.97, (double)read / expected), superRes ? [NSString stringWithFormat:@"超分 %ld / %ld 帧", (long)read, (long)expected]
                                                                   : [NSString stringWithFormat:@"处理 %ld / %ld 帧", (long)read, (long)expected]);
            if (!fps60) { emit(cur.buf, cur.t); continue; }
            if (prev) {
                // 3) 在 prev 和 cur 之间插出落在这段时间里的 60 帧
                NSInteger stop = MIN(totalOut, (NSInteger)ceil((cur.t - 1e-6) * 60));
                VTFrameRateConversionParametersSubmissionMode mode = lastInterpolationEnd == prev.t
                    ? VTFrameRateConversionParametersSubmissionModeSequential : VTFrameRateConversionParametersSubmissionModeRandom;
                while (nextOut < stop && !loopFail && !loopCancelled) {
                    @autoreleasepool {
                        double ot = nextOut / 60.0;
                        if (ot <= prev.t + (cur.t - prev.t) * 0.02) {
                            emit(prev.buf, ot);
                            nextOut++;
                            continue;
                        }
                        // 长时间无新帧的 VFR 素材也只暂存少量输出缓冲区。
                        NSInteger count = MIN(3, stop - nextOut);
                        NSError *fe = nil;
                        NSArray *frames = LPInterpolateBatch(frcProc, frcDstPool, prev, cur, nextOut, count, mode, &fe);
                        if (!frames) LOOPFAIL(([NSString stringWithFormat:@"补帧失败：%@", fe.localizedDescription ?: @"参数无效"]));
                        for (VTFrameProcessorFrame *frame in frames) {
                            if (!emit(frame.buffer, nextOut / 60.0)) break;
                            nextOut++;
                        }
                        mode = VTFrameRateConversionParametersSubmissionModeSequentialReferencesUnchanged;
                        lastInterpolationEnd = cur.t;
                    }
                }
            }
            prev = cur;
        }
    }
    #undef LOOPFAIL
    if (reader.status == AVAssetReaderStatusFailed) loopFail = reader.error.localizedDescription ?: @"读取失败";
    if (!read && !loopFail) loopFail = @"所选时段没有可解码的视频帧";
    if (fps60 && prev) while (nextOut < totalOut && !loopFail && !loopCancelled) {
        @autoreleasepool { emit(prev.buf, nextOut / 60.0); nextOut++; }
    }
    if (loopCancelled || loopFail) {
        [reader cancelReading]; [writer cancelWriting];
        [srProc endSession]; [frcProc endSession];
        prev = nil; srPrevIn = nil; srPrevOut = nil;   // 先放掉还拿着的帧，再释放池
        releaseAll();
        [[NSFileManager defaultManager] removeItemAtURL:outURL error:nil];
        if (loopCancelled) {
            if (error) *error = [NSError errorWithDomain:@"LPEnhancer" code:2 userInfo:@{NSLocalizedDescriptionKey: @"已取消"}];
            return NO;
        }
        FAIL(loopFail);
    }

    [srProc endSession]; [frcProc endSession];
    if (fps60) [writer endSessionAtSourceTime:CMTimeMake(written, 60)];
    [vin markAsFinished];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    releaseAll();
    if (writer.status != AVAssetWriterStatusCompleted) FAIL(writer.error.localizedDescription ?: @"写增强视频失败");
    progress(1, [NSString stringWithFormat:@"增强完成：%ld 帧", (long)written]);
    return YES;
    #undef FAIL
}

@end
