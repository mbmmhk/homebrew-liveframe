#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 画质增强：苹果 AI 超分（×4 再缩到 2 倍）→ 苹果 AI 补帧到 60 帧 → 可选 iPhone 质感
/// hevc：YES 用 HEVC 编码（体积小），NO 用 H.264（兼容好）
@interface LPEnhancer : NSObject

/// 把 asset 的 [start, end] 秒做增强，写到 outURL（只有画面，时间从 0 开始）。
/// progress 在后台线程回调：fraction 0–1，stage 是给人看的阶段说明。
/// shouldCancel 每帧检查一次，返回 YES 就停下并报错（错误码 2 = 已取消）。
+ (BOOL)enhanceAsset:(AVAsset *)asset
               start:(double)start
                 end:(double)end
            superRes:(BOOL)superRes
               fps60:(BOOL)fps60
                look:(BOOL)look
                hevc:(BOOL)hevc
              outURL:(NSURL *)outURL
            progress:(void (^)(double fraction, NSString *stage))progress
        shouldCancel:(BOOL (^ _Nullable)(void))shouldCancel
               error:(NSError **)error;

/// 这个尺寸能否做苹果超分（竖版会自动旋转处理）
+ (BOOL)superResSupportedForWidth:(NSInteger)width height:(NSInteger)height;

@end

NS_ASSUME_NONNULL_END
