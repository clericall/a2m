#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface MDShareServer : NSObject

+ (instancetype)sharedServer;

/// Scans MusicDrop's folders for audio files and starts a LAN HTTP server.
/// Returns a URL that opens a simple web player, or nil on failure.
- (nullable NSURL *)startSharingWithError:(NSError **)error;

- (void)stopSharing;

@property (nonatomic, readonly, getter=isSharing) BOOL sharing;
- (NSUInteger)trackCount;

@end

NS_ASSUME_NONNULL_END
