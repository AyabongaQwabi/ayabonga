import { Qwabi, requireQwabi } from '../src/native';

describe('native bridge wrapper', () => {
  it('is absent under Jest (no device build)', () => {
    expect(Qwabi).toBeNull();
  });

  it('throws a clear error when used without the native module', () => {
    expect(() => requireQwabi()).toThrow(/native module unavailable/i);
  });
});
