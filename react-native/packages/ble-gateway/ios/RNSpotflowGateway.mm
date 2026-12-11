// The TurboModule for src/NativeSpotflowGateway.ts on iOS: hands every call to SpotflowGatewayBridge
// (SpotflowGatewayBridge.swift), which runs the gateway.

#import <CoreBluetooth/CoreBluetooth.h>
#import <Foundation/Foundation.h>
#import <SpotflowGatewaySpec/SpotflowGatewaySpec.h>

// The header Swift generates for this pod's @objc classes. Its own imports need ObjC modules, which
// Objective-C++ doesn't enable: the frameworks it uses are imported above.
#if __has_include(<SpotflowReactNativeBleGateway/SpotflowReactNativeBleGateway-Swift.h>)
#import <SpotflowReactNativeBleGateway/SpotflowReactNativeBleGateway-Swift.h>
#else
#import "SpotflowReactNativeBleGateway-Swift.h"
#endif

@interface RNSpotflowGateway : NativeSpotflowGatewaySpecBase <NativeSpotflowGatewaySpec>
@end

@implementation RNSpotflowGateway {
  SpotflowGatewayBridge *_gateway;
  dispatch_queue_t _queue;
  /// Set by `invalidate`; read and written on `_queue` only.
  BOOL _invalidated;
}

RCT_EXPORT_MODULE(SpotflowGateway)

+ (BOOL)requiresMainQueueSetup
{
  return NO;
}

- (instancetype)init
{
  if (self = [super init]) {
    // Serial: link results and notifications reach the gateway in the order JS sent them.
    _queue = dispatch_queue_create("io.spotflow.reactnative.gateway", DISPATCH_QUEUE_SERIAL);
    __weak RNSpotflowGateway *weakSelf = self;
    _gateway = [[SpotflowGatewayBridge alloc]
        initWithEmitLinkRequest:^(NSDictionary *value) {
          [weakSelf emitOnQueue:^(RNSpotflowGateway *module) {
            [module emitOnLinkRequest:value];
          }];
        }
        emitAttachmentState:^(NSDictionary *value) {
          [weakSelf emitOnQueue:^(RNSpotflowGateway *module) {
            [module emitOnAttachmentState:value];
          }];
        }];
  }
  return self;
}

/// Emits on the method queue, and not once the module is invalidated: React Native tears the JS side of
/// the module down right after `invalidate`, which runs on this queue, and the gateway emits from any
/// thread.
- (void)emitOnQueue:(void (^)(RNSpotflowGateway *module))emit
{
  __weak RNSpotflowGateway *weakSelf = self;
  dispatch_async(_queue, ^{
    RNSpotflowGateway *module = weakSelf;
    if (module != nil && !module->_invalidated) {
      emit(module);
    }
  });
}

- (dispatch_queue_t)methodQueue
{
  return _queue;
}

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params
{
  return std::make_shared<facebook::react::NativeSpotflowGatewaySpecJSI>(params);
}

/// Rejections carry the GATT status in `userInfo`, as on Android, and whether the pairing was lost.
static void (^rejecter(RCTPromiseRejectBlock reject))(NSString *, NSString *, NSNumber *, BOOL)
{
  return ^(NSString *code, NSString *message, NSNumber *gattStatus, BOOL pairingLost) {
    NSMutableDictionary *info = [NSMutableDictionary new];
    info[@"gattStatus"] = gattStatus;
    if (pairingLost) info[@"pairingLost"] = @YES;
    NSError *error = info.count == 0 ? nil : [NSError errorWithDomain:@"SpotflowGateway" code:0 userInfo:info];
    reject(code, message, error);
  };
}

- (void)configure:(JS::NativeSpotflowGateway::NativeGatewayOptions &)options
          resolve:(RCTPromiseResolveBlock)resolve
           reject:(RCTPromiseRejectBlock)reject
{
  NSMutableDictionary *map = [NSMutableDictionary new];
  map[@"ingestKeySource"] = options.ingestKeySource();
  map[@"ingestKey"] = options.ingestKey();
  if (auto endpoint = options.endpoint()) {
    NSMutableDictionary *endpointMap = [NSMutableDictionary new];
    endpointMap[@"host"] = endpoint->host();
    if (auto port = endpoint->port()) endpointMap[@"port"] = @(*port);
    map[@"endpoint"] = endpointMap;
  }
  if (auto bytes = options.ramBufferBytes()) map[@"ramBufferBytes"] = @(*bytes);
  if (auto bytes = options.flashBufferBytes()) map[@"flashBufferBytes"] = @(*bytes);
  if (auto enabled = options.otaEnabled()) map[@"otaEnabled"] = @(*enabled);
  if (auto bytes = options.otaMaxArtifactBytes()) map[@"otaMaxArtifactBytes"] = @(*bytes);
  [_gateway configure:map resolve:resolve reject:rejecter(reject)];
}

- (void)shutdown:(double)gatewayId
{
  [_gateway shutdown:(NSInteger)gatewayId];
}

- (NSNumber *)openLink:(NSString *)peripheralId maxWritePayloadBytes:(double)maxWritePayloadBytes
{
  return @([_gateway openLink:peripheralId maxWritePayloadBytes:(NSInteger)maxWritePayloadBytes]);
}

- (void)setMaxWritePayloadBytes:(double)linkId bytes:(double)bytes
{
  [_gateway setMaxWritePayloadBytes:(NSInteger)linkId bytes:(NSInteger)bytes];
}

- (void)linkDisconnected:(double)linkId
{
  [_gateway linkDisconnected:(NSInteger)linkId];
}

- (void)resolveRequest:(double)linkId requestId:(double)requestId value:(NSArray *)value
{
  [_gateway resolveRequest:(NSInteger)linkId requestId:(NSInteger)requestId value:value];
}

- (void)rejectRequest:(double)linkId
            requestId:(double)requestId
              message:(NSString *)message
           gattStatus:(double)gattStatus
          pairingLost:(BOOL)pairingLost
{
  [_gateway rejectRequest:(NSInteger)linkId
                requestId:(NSInteger)requestId
                  message:message
               gattStatus:(NSInteger)gattStatus
              pairingLost:pairingLost];
}

- (void)pushNotification:(double)linkId seq:(double)seq value:(NSArray *)value
{
  [_gateway pushNotification:(NSInteger)linkId seq:(NSInteger)seq value:value];
}

- (void)notificationError:(double)linkId
                  message:(NSString *)message
               gattStatus:(double)gattStatus
              pairingLost:(BOOL)pairingLost
{
  [_gateway notificationError:(NSInteger)linkId message:message gattStatus:(NSInteger)gattStatus pairingLost:pairingLost];
}

- (void)readDeviceId:(double)linkId resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [_gateway readDeviceId:(NSInteger)linkId resolve:resolve reject:rejecter(reject)];
}

- (void)attach:(double)gatewayId
          linkId:(double)linkId
    attachmentId:(double)attachmentId
         resolve:(RCTPromiseResolveBlock)resolve
          reject:(RCTPromiseRejectBlock)reject
{
  [_gateway attach:(NSInteger)gatewayId
            linkId:(NSInteger)linkId
      attachmentId:(NSInteger)attachmentId
           resolve:resolve
            reject:rejecter(reject)];
}

- (void)detach:(double)attachmentId
{
  [_gateway detach:(NSInteger)attachmentId];
}

- (void)diagnosticsSnapshot:(double)gatewayId
                    resolve:(RCTPromiseResolveBlock)resolve
                     reject:(RCTPromiseRejectBlock)reject
{
  [_gateway diagnosticsSnapshot:(NSInteger)gatewayId resolve:resolve reject:rejecter(reject)];
}

/// The React context is going away (e.g. a JS reload): every JS-driven attachment ends as disconnected.
/// The gateway itself stays, with its buffers.
- (void)invalidate
{
  _invalidated = YES;
  [_gateway invalidate];
}

@end
