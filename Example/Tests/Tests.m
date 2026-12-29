#import <XCTest/XCTest.h>
#import <sqlite3.h>
#import "EventTracker.h"

// Each test has its own queue and an in-process HTTP transport.
static NSString *const uploadNotification = @"TrackerTestUpload";

@interface TrackerProtocol : NSURLProtocol
@end

@implementation TrackerProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return YES; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }

- (void)startLoading
{
    NSData *body = self.request.HTTPBody;
    NSDictionary *payload;
    if (body) {
        payload = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    } else {
        NSInputStream *stream = self.request.HTTPBodyStream;
        [stream open];
        payload = [NSJSONSerialization JSONObjectWithStream:stream options:0 error:nil];
        [stream close];
    }
    // Observe the request on the main thread before the simulated response arrives.
    void (^notify)(void) = ^{
        [NSNotificationCenter.defaultCenter postNotificationName:uploadNotification object:self.request userInfo:payload];
    };
    if (NSThread.isMainThread) {
        notify();
    } else {
        dispatch_sync(dispatch_get_main_queue(), notify);
    }
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
        statusCode:200 HTTPVersion:nil headerFields:nil];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:[@"{\"Result\":{\"Type\":\"Success\"}}" dataUsingEncoding:NSUTF8StringEncoding]];
    [self.client URLProtocolDidFinishLoading:self];
}

- (void)stopLoading {}
@end

@interface TestTracker : EventTracker
@property (nonatomic, copy) NSString *queueDirectory;
@end

static TestTracker *tracker;

@implementation TestTracker
+ (instancetype)sharedInstance { return tracker; }
- (NSString *)databaseDirectory
{
    if (!self.queueDirectory) {
        self.queueDirectory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [NSFileManager.defaultManager createDirectoryAtPath:self.queueDirectory
                               withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return self.queueDirectory;
}
// Simulate initial reachability without starting a host lookup.
- (void)startMonitoring { [TestTracker applicationDidBecomeActive]; }

// Keep simulator scheduling of the mock transport independent of background throttling.
- (dispatch_queue_t)playbackSyncQueue
{
    return dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
}

- (NSURLSessionConfiguration *)sessionConfiguration
{
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.protocolClasses = @[TrackerProtocol.class];
    return config;
}
@end

@interface EventTrackerTests : XCTestCase
@end

@implementation EventTrackerTests

- (void)setUp
{
    [super setUp];
    tracker = [TestTracker new];
}

- (void)tearDown
{
    [self configureProduction:NO];
    tracker = nil;
    [super tearDown];
}

- (void)configureProduction:(BOOL)production
{
    [TestTracker initializeWithApiKey:@"sample&key" appDomain:@"example.test" appName:@"Example"
                          appVersion:@"1" isProduction:production trackLocation:NO];
}

- (void)testSwitchingOffProductionDiscardsTheTrackingKey
{
    [self configureProduction:YES];
    XCTAssertEqualObjects(tracker.apiKey, @"sample&key");

    [TestTracker initializeWithApiKey:@"test" appDomain:@"example.test" appName:@"Example"
                          appVersion:@"1" isProduction:NO];
    XCTAssertNil(tracker.apiKey);
}

- (void)testProductionDoesNotReplayUnlabelledEventsFromAnOlderVersion
{
    NSString *legacy = [tracker.queueDirectory stringByAppendingPathComponent:@"event_tracker.sqlite"];
    sqlite3 *db = NULL;
    XCTAssertEqual(sqlite3_open(legacy.UTF8String, &db), SQLITE_OK);
    const char *seed = "CREATE TABLE IF NOT EXISTS events (id INTEGER PRIMARY KEY, timestamp LONG, has_location_data INTEGER, request TEXT);"
                       "INSERT INTO events VALUES (1, 1, 1, '{\"refId\":\"legacy\"}');";
    XCTAssertEqual(sqlite3_exec(db, seed, NULL, NULL, NULL), SQLITE_OK);
    sqlite3_close(db);

    NSData *original = [NSData dataWithContentsOfFile:legacy];
    XCTAssertNotNil(original);
    [self expectUploadAtPath:@"/VideoPlayEvent" refID:@"new-play"];
    [self configureProduction:YES];
    [self play:@"new-play"];
    [self waitForExpectationsWithTimeout:15 handler:nil];
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:legacy], original);
}

- (void)play:(NSString *)refID
{
    [TestTracker trackPlayEventWithRefID:refID apiSessionID:@"sample" streaming:YES
                  mediaViewTimeInSeconds:5 mediaEngagementOver75Percent:NO];
}

- (void)expectUploadAtPath:(NSString *)path refID:(NSString *)refID
{
    [self expectationForNotification:uploadNotification object:nil handler:^BOOL(NSNotification *note) {
        NSURLRequest *request = note.object;
        if (![request.URL.path isEqualToString:path]) return NO;
        XCTAssertEqualObjects(request.HTTPMethod, @"POST");
        NSString *expected = [NSString stringWithFormat:@"https://analytics.arclight.org%@/?apiKey=sample%%26key", path];
        XCTAssertEqualObjects(request.URL.absoluteString, expected);
        XCTAssertEqual([note.userInfo[@"events"] count], 1u);
        XCTAssertEqualObjects([note.userInfo[@"events"] firstObject][@"refId"], refID);
        return YES;
    }];
}

- (void)testEventUploadsDeclineRedirects
{
    id<NSURLSessionTaskDelegate> delegate = (id)tracker;
    for (NSString *target in @[@"http://example.test/", @"https://example.test/"]) {
        NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:target]];
        NSURLSession *session = NSURLSession.sharedSession;
        NSURLSessionTask *task = [session dataTaskWithRequest:request];
        NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:request.URL statusCode:307
                                                               HTTPVersion:nil headerFields:nil];
        __block BOOL declined = NO;
        [delegate URLSession:session task:task willPerformHTTPRedirection:response newRequest:request
           completionHandler:^(NSURLRequest *next) {
            declined = next == nil;
        }];
        [task cancel];
        XCTAssertTrue(declined);
    }
}

- (void)share:(NSString *)refID
{
    [TestTracker trackShareEventFromShareMethod:kShareMethodEmail refID:refID apiSessionID:@"sample"];
}

- (void)testOnlyProductionEventsAreDeliveredAfterSwitchingModes
{
    [self expectUploadAtPath:@"/VideoPlayEvent" refID:@"production-play"];
    [self expectUploadAtPath:@"/ShareEvent" refID:@"production-share"];
    [TestTracker applicationDidBecomeActive];
    [self play:@"unconfigured"];
    [self share:@"unconfigured"];
    [self configureProduction:YES];
    [self configureProduction:NO];
    [self play:@"test-play"];
    [self share:@"test-share"];
    [TestTracker applicationDidBecomeActive];

    [self configureProduction:YES];
    [self play:@"production-play"];
    [self share:@"production-share"];
    [self waitForExpectationsWithTimeout:15 handler:nil];
}

- (void)testDisabledTrackingLeavesPendingProductionPlaysForLater
{
    [self configureProduction:YES];
    [self seedPendingPlays:NO];
    [self configureProduction:NO];
    XCTestExpectation *upload = [self expectationForNotification:uploadNotification object:nil handler:nil];
    upload.inverted = YES;
    [TestTracker applicationDidBecomeActive];
    [self play:@"test"];
    [self share:@"test"];
    [self waitForExpectationsWithTimeout:0.5 handler:nil];

    [self expectUploadAtPath:@"/VideoPlayEvent" refID:@"pending"];
    [self configureProduction:YES];
    [self waitForExpectationsWithTimeout:15 handler:nil];
}

- (void)seedPendingPlays:(BOOL)includeSecondPlay
{
    NSString *queue = [tracker.queueDirectory stringByAppendingPathComponent:@"event_tracker_production.sqlite"];
    sqlite3 *db = NULL;
    XCTAssertEqual(sqlite3_open_v2(queue.UTF8String, &db, SQLITE_OPEN_READWRITE, NULL), SQLITE_OK);
    XCTAssertEqual(sqlite3_exec(db, "INSERT INTO events VALUES (1, 1, 1, '{\"refId\":\"pending\"}');",
                                NULL, NULL, NULL), SQLITE_OK);
    if (includeSecondPlay) {
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO events VALUES (2, 2, 1, '{\"refId\":\"second\"}');",
                                    NULL, NULL, NULL), SQLITE_OK);
    }
    sqlite3_close(db);
}

- (void)testReinitializingProductionKeepsSubmittedShares
{
    [self configureProduction:YES];
    [self expectUploadAtPath:@"/ShareEvent" refID:@"submitted"];
    [self share:@"submitted"];
    [self configureProduction:YES];
    [self waitForExpectationsWithTimeout:15 handler:nil];
}

- (void)testReenablingDuringAnUploadResumesTheRemainingPlays
{
    [self seedPendingPlays:YES];
    [TestTracker applicationDidBecomeActive];
    NSMutableArray *plays = [NSMutableArray array];
    [self expectationForNotification:uploadNotification object:nil handler:^BOOL(NSNotification *note) {
        NSString *refID = [note.userInfo[@"events"] firstObject][@"refId"];
        [plays addObject:refID];
        if (plays.count == 1) {
            [self configureProduction:NO];
            [self configureProduction:YES];
            return NO;
        }
        XCTAssertEqualObjects(plays, (@[@"pending", @"second"]));
        return YES;
    }];
    [self configureProduction:YES];
    [self waitForExpectationsWithTimeout:15 handler:nil];
}

@end
