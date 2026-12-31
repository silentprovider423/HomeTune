#import <AVFoundation/AVFoundation.h>
#import <TargetConditionals.h>

#if TARGET_OS_OSX
#import <CoreAudio/CoreAudio.h>

NS_ASSUME_NONNULL_BEGIN

/// Direkte Ausgabe an die Soundkarte (nur Mac): Das Gerät gehört so lange allein HomeTune, läuft in der Abtastrate
/// des Titels und bekommt die Samples unverändert – kein Mischen, kein Umrechnen, keine Systemlautstärke von macOS
/// dazwischen. Beim Schließen bekommt das Gerät sein altes Format zurück und wird wieder freigegeben.
NS_SWIFT_SENDABLE
@interface HTExclusiveOutput : NSObject

/// Abtastrate, die das Gerät für einen Titel mit `rate` nutzen würde (= rate, wenn es sie beherrscht; 0 = ungeeignet)
+ (double)rateOfDevice:(AudioObjectID)device forRate:(double)rate;

/// Übernimmt das Gerät. `rate` muss eine von `rateOfDevice:forRate:` sein; `bits` = Auflösung des Titels.
- (nullable instancetype)initWithDevice:(AudioObjectID)device rate:(double)rate bits:(NSInteger)bits
                                  error:(NSError **)error NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly) AudioObjectID device;
@property (nonatomic, readonly) double rate;
/// Auflösung am Gerät (Bit je Sample)
@property (nonatomic, readonly) NSInteger bits;
/// Lautstärke 0…1; bei 1 bleiben die Samples unverändert
@property (atomic) float volume;

/// Stereo, Float32, nicht verschränkt. Nimmt so viele Frames ab `offset`, wie Platz ist, und gibt die Zahl zurück.
- (NSInteger)write:(AVAudioPCMBuffer *)buffer from:(NSInteger)offset;
/// Bisher ausgegebene Frames (seit dem Öffnen, ohne Verworfenes)
@property (nonatomic, readonly) int64_t playedFrames;
/// Eingereihte, noch nicht ausgegebene Frames
@property (nonatomic, readonly) NSInteger waitingFrames;
@property (nonatomic, readonly) int64_t underruns;
@property (nonatomic, readonly) BOOL running;
/// Gerät noch da und noch unser?
@property (nonatomic, readonly) BOOL alive;

- (BOOL)start;
/// Hält an; Eingereihtes bleibt stehen.
- (void)pause;
/// Verwirft Eingereihtes (nur angehalten aufrufen)
- (void)flush;
- (void)close;

/// Für Tests: schreibt die nächsten Frames wie der Audio-Thread in einen verschränkten Puffer
- (void)renderInto:(float *)samples frames:(NSInteger)frames channels:(NSInteger)channels;
/// Für Tests: ohne Gerät
- (instancetype)initForTestingWithRate:(double)rate NS_DESIGNATED_INITIALIZER;

@end

NS_ASSUME_NONNULL_END
#endif
