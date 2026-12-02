#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Vision/Vision.h>
#import <CoreImage/CoreImage.h>
#import <notify.h>

static NSString *const kDir = @"/var/mobile/Library/FaceUnlock";
static NSString *const kFaces = @"/var/mobile/Library/FaceUnlock/faces.data";
static NSString *const kConfig = @"/var/mobile/Library/Preferences/com.user.faceunlock.plist";

@interface SBLockScreenManager : NSObject
+ (instancetype)sharedInstance;
- (BOOL)isUILocked;
- (BOOL)attemptUnlockWithPasscode:(id)p finishUIUnlock:(BOOL)f;
- (BOOL)attemptUnlockWithPasscode:(id)p mesa:(BOOL)m finishUIUnlock:(BOOL)f completion:(id)c;
- (void)unlockUIFromSource:(int)s withOptions:(id)o;
@end

@interface FUController : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSMutableArray<VNFeaturePrintObservation *> *samples;
@property (nonatomic, strong) NSArray<VNFeaturePrintObservation *> *known;
@property (nonatomic, strong) NSDate *started;
@property (nonatomic, strong) NSDate *last;
@property (nonatomic, assign) BOOL running, enrolling;
@property (nonatomic, assign) float threshold;
@property (nonatomic, strong) NSString *passcode;
+ (instancetype)shared;
- (void)start;
- (void)stop;
- (void)beginEnroll;
@end

@implementation FUController

+ (instancetype)shared {
    static FUController *c; static dispatch_once_t t;
    dispatch_once(&t, ^{ c = [FUController new]; c.queue = dispatch_queue_create("faceunlock", 0); });
    return c;
}

- (void)loadConfig {
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:kConfig];
    self.passcode = cfg[@"passcode"];
    self.threshold = cfg[@"threshold"] ? [cfg[@"threshold"] floatValue] : 0.45f;
    NSData *d = [NSData dataWithContentsOfFile:kFaces];
    NSArray *out = nil;
    if (d) {
        NSSet *cls = [NSSet setWithObjects:NSArray.class, VNFeaturePrintObservation.class, nil];
        out = [NSKeyedUnarchiver unarchivedObjectOfClasses:cls fromData:d error:nil];
    }
    self.known = out ?: @[];
}

- (void)start {
    if (self.running) return;
    [self loadConfig];
    if (!self.enrolling && self.known.count == 0) return;
    self.running = YES;
    self.started = [NSDate date];
    dispatch_async(self.queue, ^{
        AVCaptureDevice *cam = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                                  mediaType:AVMediaTypeVideo
                                                                   position:AVCaptureDevicePositionFront];
        if (!cam) { self.running = NO; return; }
        AVCaptureDeviceInput *in = [AVCaptureDeviceInput deviceInputWithDevice:cam error:nil];
        AVCaptureVideoDataOutput *out = [AVCaptureVideoDataOutput new];
        out.alwaysDiscardsLateVideoFrames = YES;
        [out setSampleBufferDelegate:self queue:self.queue];
        AVCaptureSession *s = [AVCaptureSession new];
        s.sessionPreset = AVCaptureSessionPreset640x480;
        if (in && [s canAddInput:in]) [s addInput:in];
        if ([s canAddOutput:out]) [s addOutput:out];
        AVCaptureConnection *c = [out connectionWithMediaType:AVMediaTypeVideo];
        if (c.isVideoOrientationSupported) c.videoOrientation = AVCaptureVideoOrientationPortrait;
        self.session = s;
        [s startRunning];
    });
}

- (void)stop {
    self.running = NO;
    dispatch_async(self.queue, ^{ [self.session stopRunning]; self.session = nil; });
}

- (void)beginEnroll {
    self.enrolling = YES;
    self.samples = [NSMutableArray array];
    [self stop];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self start]; });
}

- (VNFeaturePrintObservation *)printFromBuffer:(CVPixelBufferRef)pb {
    VNDetectFaceRectanglesRequest *fr = [VNDetectFaceRectanglesRequest new];
    VNImageRequestHandler *h = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:pb options:@{}];
    if (![h performRequests:@[fr] error:nil]) return nil;
    VNFaceObservation *face = fr.results.firstObject;
    if (!face) return nil;
    CIImage *img = [CIImage imageWithCVPixelBuffer:pb];
    CGRect r = VNImageRectForNormalizedRect(face.boundingBox, (size_t)img.extent.size.width, (size_t)img.extent.size.height);
    r = CGRectIntersection(CGRectInset(r, -r.size.width * 0.1, -r.size.height * 0.1), img.extent);
    CIImage *crop = [img imageByCroppingToRect:r];
    VNGenerateImageFeaturePrintRequest *pr = [VNGenerateImageFeaturePrintRequest new];
    VNImageRequestHandler *h2 = [[VNImageRequestHandler alloc] initWithCIImage:crop options:@{}];
    if (![h2 performRequests:@[pr] error:nil]) return nil;
    return (VNFeaturePrintObservation *)pr.results.firstObject;
}

- (void)captureOutput:(AVCaptureOutput *)o didOutputSampleBuffer:(CMSampleBufferRef)sb fromConnection:(AVCaptureConnection *)c {
    if (!self.running) return;
    if ([[NSDate date] timeIntervalSinceDate:self.started] > (self.enrolling ? 20 : 6)) { [self stop]; return; }
    if (self.last && [[NSDate date] timeIntervalSinceDate:self.last] < 0.4) return;
    self.last = [NSDate date];
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
    if (!pb) return;
    VNFeaturePrintObservation *p = [self printFromBuffer:pb];
    if (!p) return;

    if (self.enrolling) {
        [self.samples addObject:p];
        if (self.samples.count >= 6) {
            NSData *d = [NSKeyedArchiver archivedDataWithRootObject:self.samples requiringSecureCoding:YES error:nil];
            [[NSFileManager defaultManager] createDirectoryAtPath:kDir withIntermediateDirectories:YES attributes:nil error:nil];
            [d writeToFile:kFaces atomically:YES];
            self.enrolling = NO;
            [self stop];
            notify_post("com.user.faceunlock.enrolled");
        }
        return;
    }

    float best = 999;
    for (VNFeaturePrintObservation *k in self.known) {
        float dist = 0;
        if ([k computeDistance:&dist toFeaturePrintObservation:p error:nil] && dist < best) best = dist;
    }
    if (best < self.threshold) {
        [self stop];
        dispatch_async(dispatch_get_main_queue(), ^{ [self unlock]; });
    }
}

- (void)unlock {
    SBLockScreenManager *m = [%c(SBLockScreenManager) sharedInstance];
    if (![m isUILocked]) return;
    if (self.passcode.length) {
        if ([m respondsToSelector:@selector(attemptUnlockWithPasscode:mesa:finishUIUnlock:completion:)])
            [m attemptUnlockWithPasscode:self.passcode mesa:NO finishUIUnlock:YES completion:nil];
        else if ([m respondsToSelector:@selector(attemptUnlockWithPasscode:finishUIUnlock:)])
            [m attemptUnlockWithPasscode:self.passcode finishUIUnlock:YES];
    } else {
        [m unlockUIFromSource:17 withOptions:nil];
    }
}
@end

%hook CSCoverSheetViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if ([[%c(SBLockScreenManager) sharedInstance] isUILocked]) [[FUController shared] start];
}
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    [[FUController shared] stop];
}
%end

static void clearCB(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef u) {
    [[NSFileManager defaultManager] removeItemAtPath:kFaces error:nil];
}

static void enrollCB(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef u) {
    dispatch_async(dispatch_get_main_queue(), ^{ [[FUController shared] beginEnroll]; });
}

%ctor {
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, enrollCB,
        CFSTR("com.user.faceunlock.enroll"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, clearCB,
        CFSTR("com.user.faceunlock.clear"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}
