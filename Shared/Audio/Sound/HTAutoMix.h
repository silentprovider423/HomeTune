#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Aufbau eines Titels: Anfang/Ende der Musik, Takt, Teile (unveränderlich)
NS_SWIFT_SENDABLE
@interface HTSongShape : NSObject
- (instancetype)init NS_UNAVAILABLE;
@property (nonatomic, readonly) double length;
/// Erster und letzter Ton (Sekunden)
@property (nonatomic, readonly) double start;
@property (nonatomic, readonly) double end;
/// Schläge je Minute (0 = kein klarer Takt)
@property (nonatomic, readonly) double bpm;
/// Derselbe Titel mit eigenem Anfang/Ende (ohne Taktplan → sanftes Überblenden)
- (HTSongShape *)limitedFrom:(double)start to:(double)end;
/// Nur Anfang und Ende bekannt (z. B. sehr lange Titel)
+ (HTSongShape *)plainWithLength:(double)length start:(double)start end:(double)end;
@end

/// Misst den Aufbau, während der Titel gelesen wird
@interface HTSongAnalyzer : NSObject
- (instancetype)initWithSampleRate:(double)rate channels:(NSInteger)channels NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (void)push:(AVAudioPCMBuffer *)buffer;
- (HTSongShape *)finish;
@end

typedef NS_ENUM(NSInteger, HTMixStyle) {
    HTMixStyleSwap = 0,
    HTMixStyleBuild,
    HTMixStyleLoop,
    HTMixStyleFade,
    HTMixStyleJoined,
    /// Einfaches Überblenden gleicher Leistung
    HTMixStyleCrossfade,
};
typedef NS_ENUM(NSInteger, HTMixLength) { HTMixLengthShort = 0, HTMixLengthMedium, HTMixLengthLong };

/// Ein geplanter Übergang (unveränderlich)
NS_SWIFT_SENDABLE
@interface HTMixPlan : NSObject
- (instancetype)init NS_UNAVAILABLE;

/// AutoMix. `words`: Gesungenes als [Anfang, Ende, Anfang, Ende …] in Sekunden (nil = unbekannt).
/// nil = keine Zeit mehr für einen Übergang nach `earliest`.
+ (nullable HTMixPlan *)planFrom:(HTSongShape *)current to:(HTSongShape *)next
                    currentWords:(nullable NSArray<NSNumber *> *)currentWords nextWords:(nullable NSArray<NSNumber *> *)nextWords
                        earliest:(double)earliest length:(HTMixLength)length
                       lastStyle:(NSInteger)lastStyle;
/// Einfaches Überblenden über `seconds` (Stille an den Enden fällt weg)
+ (nullable HTMixPlan *)crossfadeFrom:(HTSongShape *)current to:(HTSongShape *)next seconds:(double)seconds earliest:(double)earliest;

@property (nonatomic, readonly) HTMixStyle style;
/// Sekunde des laufenden Titels, ab der der Übergang gespielt wird
@property (nonatomic, readonly) double leaves;
/// So lange sind beide zu hören
@property (nonatomic, readonly) double length;
/// Danach gilt der nächste Titel als der laufende
@property (nonatomic, readonly) double swap;
/// Gebrauchte Ausschnitte (Sekunden)
@property (nonatomic, readonly) double currentFrom;
@property (nonatomic, readonly) double currentTo;
@property (nonatomic, readonly) double nextFrom;
@property (nonatomic, readonly) double nextTo;
/// Stelle im laufenden bzw. nächsten Titel, `time` Sekunden nach Beginn des Übergangs
- (double)currentAt:(double)time;
- (double)nextAt:(double)time;

/// Rechnet den Übergang. Beide Puffer: Float32, nicht verschränkt, gleiche Rate und Kanäle; `…Start` = Frame des
/// Titels, mit dem der Puffer beginnt; `…Gain` = Lautstärke der beiden Titel (Faktor). `nextFrame` = Frame des
/// nächsten Titels, mit dem es danach weitergeht.
- (nullable AVAudioPCMBuffer *)renderCurrent:(AVAudioPCMBuffer *)current start:(int64_t)currentStart gain:(float)currentGain
                                        next:(AVAudioPCMBuffer *)next start:(int64_t)nextStart gain:(float)nextGain
                                   nextFrame:(int64_t *)nextFrame;
@end

NS_ASSUME_NONNULL_END
