// The TurboModule spec: codegen generates the Android base class (NativeSpotflowGatewaySpec) and the iOS
// protocol from this file. Keep it in step with android/src/main/java/io/spotflow/reactnative/
// SpotflowGatewayModule.kt and ios/RNSpotflowGateway.mm.
import type { CodegenTypes, TurboModule } from 'react-native';
import { TurboModuleRegistry } from 'react-native';

export type NativeGatewayOptions = {
  ingestKeySource?: string;
  ingestKey?: string;
  endpoint?: { host: string; port?: number };
  ramBufferBytes?: number;
  flashBufferBytes?: number;
  otaEnabled?: boolean;
  otaMaxArtifactBytes?: number;
};

/** A GATT operation for the JS driver of link `linkId`. `frames` is empty except for writes. */
export type NativeLinkRequest = {
  linkId: number;
  requestId: number;
  op: string;
  service: string;
  characteristic: string;
  frames: ReadonlyArray<ReadonlyArray<number>>;
};

/** `type` is starting, ready (with `deviceId`) or ended (with `result`). */
export type NativeAttachmentState = {
  attachmentId: number;
  type: string;
  deviceId?: string;
  result?: { reason: string; error?: { kind: string; message: string; gattStatus?: number | null } | null };
};

export interface Spec extends TurboModule {
  /** Resolves with the ID of the gateway for `options`, which the other gateway calls take. */
  configure(options: NativeGatewayOptions): Promise<number>;
  /** Shuts the gateway with `gatewayId` down, unless another one has replaced it already. */
  shutdown(gatewayId: number): void;

  /** Registers a link the JS driver serves; returns its ID. */
  openLink(peripheralId: string, maxWritePayloadBytes: number): number;
  setMaxWritePayloadBytes(linkId: number, bytes: number): void;
  linkDisconnected(linkId: number): void;
  resolveRequest(linkId: number, requestId: number, value: ReadonlyArray<number>): void;
  /**
   * `gattStatus` is -1 when the stack reported none. `pairingLost`: the device no longer accepts this
   * phone's pairing (iOS reports it as such; Android ignores it and watches the bond state instead).
   */
  rejectRequest(linkId: number, requestId: number, message: string, gattStatus: number, pairingLost: boolean): void;
  /** `seq` counts the link's values from 0, so the module detects a lost or reordered one. */
  pushNotification(linkId: number, seq: number, value: ReadonlyArray<number>): void;
  notificationError(linkId: number, message: string, gattStatus: number, pairingLost: boolean): void;

  readDeviceId(linkId: number): Promise<string>;
  /** Rejects if the gateway with `gatewayId` has been shut down or replaced. */
  attach(gatewayId: number, linkId: number, attachmentId: number): Promise<void>;
  detach(attachmentId: number): void;
  /** Rejects if the gateway with `gatewayId` has been shut down or replaced. */
  diagnosticsSnapshot(gatewayId: number): Promise<CodegenTypes.UnsafeObject>;

  readonly onLinkRequest: CodegenTypes.EventEmitter<NativeLinkRequest>;
  readonly onAttachmentState: CodegenTypes.EventEmitter<NativeAttachmentState>;
}

export default TurboModuleRegistry.get<Spec>('SpotflowGateway');
