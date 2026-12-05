import { NativeModules } from 'react-native';

export type OwnerState = {
  deviceOwner: boolean;
  adminActive: boolean;
  enrolled: boolean;
  deviceId: string;
  lost: boolean;
  relayOptIn: boolean;
  mapOptIn: boolean;
};

type QwabiNative = {
  isDeviceOwner(): Promise<boolean>;
  getOwnerState(): Promise<OwnerState>;
  setEndpoints(opts: { baseUrl: string; appKey: string }): Promise<boolean>;
  saveEnrollment(opts: {
    deviceId: string;
    deviceToken: string;
    beaconSecret: string;
    relayOptIn: boolean;
    mapOptIn: boolean;
  }): Promise<boolean>;
  grantRuntimePermissions(): Promise<boolean>;
  applyFactoryResetProtection(accounts: string[]): Promise<boolean>;
  startProtection(): Promise<boolean>;
  stopProtection(): Promise<boolean>;
  reportNow(): Promise<boolean>;
  remoteLock(): Promise<boolean>;
  remoteWipe(): Promise<boolean>;
};

// Present only on Android device builds. Guard so Metro / tests don't crash.
export const Qwabi: QwabiNative | null = NativeModules.QwabiTrack ?? null;

export function requireQwabi(): QwabiNative {
  if (!Qwabi) {
    throw new Error('QwabiTrack native module unavailable — run a device/emulator build.');
  }
  return Qwabi;
}
