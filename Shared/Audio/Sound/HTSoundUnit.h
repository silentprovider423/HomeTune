#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

NS_ASSUME_NONNULL_BEGIN

/// Art eines Filters (gleiche Reihenfolge wie `ht::Kind`)
typedef NS_ENUM(NSInteger, HTFilterKind) {
    HTFilterKindPeak = 0,
    HTFilterKindLowShelf,
    HTFilterKindHighShelf,
    HTFilterKindLowPass,
    HTFilterKindHighPass,
    HTFilterKindNotch,
};

/// Ein Punkt des Equalizers
typedef struct {
    BOOL on;
    HTFilterKind kind;
    float frequency; // 20…20000 Hz
    float gain;      // −24…24 dB
    float q;         // 0,1…20
} HTFilterPoint;

enum { HTFilterMostPoints = 24, HTFilterBands = 10 };

/// Zehn Regler (32 Hz … 16 kHz, dB) → Filter, deren Summe genau durch die Regler läuft.
FOUNDATION_EXPORT void HTBandPoints(const float *asked, double sampleRate, HTFilterPoint *points);
/// Kurve in dB an `count` Frequenzen
FOUNDATION_EXPORT void HTFilterResponse(const HTFilterPoint *points, NSInteger pointCount, double sampleRate,
                      const float *frequencies, float *decibels, NSInteger count);
/// Höchste Anhebung der Kurve in dB (0 = hebt nirgends an)
FOUNDATION_EXPORT float HTFilterHighest(const HTFilterPoint *points, NSInteger pointCount, double sampleRate);

/// Begrenzt einen fertigen Puffer (Float32, nicht verschränkt) auf −0,2 dBFS, ohne ihn zu verschieben.
/// Unter dieser Grenze bleibt er unverändert; die letzten Samples münden im Original.
FOUNDATION_EXPORT void HTLimitBuffer(AVAudioPCMBuffer *buffer);

/// Klang-Baustein der Wiedergabe: Equalizer (bis 24 Filter), Hall und Begrenzer. Ohne Einstellungen gehen die
/// Samples unverändert (bit-genau, ohne Verzögerung) durch. Änderungen wirken sofort und ohne Knacken.
@interface HTSoundUnit : AUAudioUnit

+ (AudioComponentDescription)componentDescription;
+ (void)registerOnce;

/// Filter und Verstärkung (dB) davor; count 0 und 0 dB = aus
- (void)setPoints:(const HTFilterPoint *_Nullable)points count:(NSInteger)count gain:(float)decibels;
/// Hall 0…1 (0 = aus)
@property (nonatomic) float reverb;
/// Begrenzer auch ohne Equalizer/Hall (z. B. lauter gestellte Titel)
@property (nonatomic) BOOL limit;
/// Verändert der Baustein gerade Samples?
@property (nonatomic, readonly) BOOL processingActive;

@end

/// Misst die Lautheit eines Titels (ITU-R BS.1770-4) und seine Spitze.
@interface HTLoudnessMeter : NSObject
- (instancetype)initWithSampleRate:(double)rate channels:(NSInteger)channels NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (void)push:(AVAudioPCMBuffer *)buffer;
/// LUFS (−200 = Stille)
@property (nonatomic, readonly) double loudness;
/// Höchster Sample-Betrag (1,0 = Vollaussteuerung)
@property (nonatomic, readonly) float peak;
@end

NS_ASSUME_NONNULL_END
