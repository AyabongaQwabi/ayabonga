import React, { useCallback, useEffect, useState } from 'react';
import {
  ActivityIndicator,
  Alert,
  SafeAreaView,
  ScrollView,
  StyleSheet,
  Switch,
  Text,
  TextInput,
  TouchableOpacity,
  View,
} from 'react-native';
import type { Session } from '@supabase/supabase-js';
import { supabase, type EnrollResult } from './src/supabase';
import { requireQwabi, type OwnerState } from './src/native';
import { APP_KEY, CONSENT_VERSION, DASHBOARD_BASE_URL } from './src/config';

export default function App(): React.JSX.Element {
  const [session, setSession] = useState<Session | null>(null);
  const [loading, setLoading] = useState(true);

  useEffect(() => {
    supabase.auth.getSession().then(({ data }) => {
      setSession(data.session);
      setLoading(false);
    });
    const { data: sub } = supabase.auth.onAuthStateChange((_e, s) => setSession(s));
    return () => sub.subscription.unsubscribe();
  }, []);

  return (
    <SafeAreaView style={styles.safe}>
      <ScrollView contentContainerStyle={styles.wrap}>
        <Text style={styles.brand}>Qwabi Track</Text>
        {loading ? (
          <ActivityIndicator color="#35c08b" />
        ) : session ? (
          <Home onSignOut={() => supabase.auth.signOut()} />
        ) : (
          <Auth />
        )}
      </ScrollView>
    </SafeAreaView>
  );
}

function Auth(): React.JSX.Element {
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [busy, setBusy] = useState(false);

  const submit = async (mode: 'in' | 'up') => {
    setBusy(true);
    const fn =
      mode === 'in'
        ? supabase.auth.signInWithPassword({ email, password })
        : supabase.auth.signUp({ email, password });
    const { error } = await fn;
    setBusy(false);
    if (error) Alert.alert('Sign-in failed', error.message);
  };

  return (
    <View>
      <Text style={styles.muted}>Sign in to protect and recover this phone.</Text>
      <TextInput
        style={styles.input}
        placeholder="Email"
        placeholderTextColor="#8b98a8"
        autoCapitalize="none"
        keyboardType="email-address"
        value={email}
        onChangeText={setEmail}
      />
      <TextInput
        style={styles.input}
        placeholder="Password"
        placeholderTextColor="#8b98a8"
        secureTextEntry
        value={password}
        onChangeText={setPassword}
      />
      <Button label={busy ? 'Working…' : 'Sign in'} primary disabled={busy} onPress={() => submit('in')} />
      <Button label="Create account" disabled={busy} onPress={() => submit('up')} />
    </View>
  );
}

function Home({ onSignOut }: { onSignOut: () => void }): React.JSX.Element {
  const [state, setState] = useState<OwnerState | null>(null);
  const [err, setErr] = useState<string | null>(null);

  const refresh = useCallback(async () => {
    try {
      setState(await requireQwabi().getOwnerState());
      setErr(null);
    } catch (e) {
      setErr(e instanceof Error ? e.message : String(e));
    }
  }, []);

  useEffect(() => {
    refresh();
  }, [refresh]);

  if (err) return <Text style={styles.err}>{err}</Text>;
  if (!state) return <ActivityIndicator color="#35c08b" />;

  return (
    <View>
      <Row label="Device Owner" ok={state.deviceOwner} />
      <Row label="Enrolled" ok={state.enrolled} />
      {!state.deviceOwner ? (
        <Text style={styles.warn}>
          This phone is not Device Owner yet. On a fresh/reset phone run:{'\n'}
          adb shell dpm set-device-owner com.qwabi.track/.AdminReceiver
        </Text>
      ) : null}
      {state.enrolled ? <Controls state={state} onChange={refresh} /> : <Enroll onDone={refresh} />}
      <View style={styles.spacer} />
      <Button label="Sign out" onPress={onSignOut} />
    </View>
  );
}

function Enroll({ onDone }: { onDone: () => void }): React.JSX.Element {
  const [label, setLabel] = useState('');
  const [model, setModel] = useState('');
  const [consent, setConsent] = useState(false);
  const [relay, setRelay] = useState(true);
  const [map, setMap] = useState(true);
  const [busy, setBusy] = useState(false);

  const enroll = async () => {
    if (!consent) {
      Alert.alert('Consent needed', 'Please confirm you consent to continuous location sharing with the owner account.');
      return;
    }
    setBusy(true);
    try {
      const { data, error } = await supabase.rpc('enroll_device', {
        p_label: label || 'My phone',
        p_model: model || 'Android',
        p_consent_version: CONSENT_VERSION,
        p_relay_opt_in: relay,
        p_map_opt_in: map,
      });
      if (error) throw error;
      const result = data as EnrollResult;
      const q = requireQwabi();
      await q.setEndpoints({ baseUrl: DASHBOARD_BASE_URL, appKey: APP_KEY });
      await q.saveEnrollment({
        deviceId: result.device_id,
        deviceToken: result.device_token,
        beaconSecret: result.beacon_secret,
        relayOptIn: relay,
        mapOptIn: map,
      });
      await q.grantRuntimePermissions();
      await q.startProtection();
      Alert.alert('Enrolled', 'This phone is now protected and sharing its location with your account.');
      onDone();
    } catch (e) {
      Alert.alert('Enrolment failed', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <View style={styles.card}>
      <Text style={styles.h2}>Enrol this phone</Text>
      <TextInput style={styles.input} placeholder="Name (e.g. Mom's A15)" placeholderTextColor="#8b98a8" value={label} onChangeText={setLabel} />
      <TextInput style={styles.input} placeholder="Model (e.g. SM-A155F)" placeholderTextColor="#8b98a8" value={model} onChangeText={setModel} />
      <Toggle label="Help find other phones (relay)" value={relay} onChange={setRelay} />
      <Toggle label="Improve local map (share good fixes)" value={map} onChange={setMap} />
      <Toggle
        label="I consent to this phone continuously sharing its location with this owner account, shown by a permanent notification."
        value={consent}
        onChange={setConsent}
      />
      <Button label={busy ? 'Enrolling…' : 'Enrol & start protection'} primary disabled={busy} onPress={enroll} />
    </View>
  );
}

function Controls({ state, onChange }: { state: OwnerState; onChange: () => void }): React.JSX.Element {
  const [busy, setBusy] = useState(false);
  const act = async (fn: () => Promise<unknown>, done?: string) => {
    setBusy(true);
    try {
      await fn();
      if (done) Alert.alert('Done', done);
      onChange();
    } catch (e) {
      Alert.alert('Failed', e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <View style={styles.card}>
      <Text style={styles.h2}>Protection active</Text>
      <Text style={styles.muted}>Reporting location every minute and nearby devices every 3 minutes.</Text>
      {state.lost ? <Text style={styles.warn}>This phone is currently reported LOST.</Text> : null}
      <Button label="Report location now" disabled={busy} onPress={() => act(() => requireQwabi().reportNow())} />
      {state.deviceOwner ? (
        <Button
          label="Enable factory-reset protection"
          disabled={busy}
          onPress={() => act(() => requireQwabi().applyFactoryResetProtection([]), 'Factory reset protection enabled.')}
        />
      ) : null}
      <Button label="Stop protection" disabled={busy} onPress={() => act(() => requireQwabi().stopProtection(), 'Protection stopped.')} />
      <Text style={styles.muted}>Track and recover this phone from the dashboard: {DASHBOARD_BASE_URL}</Text>
    </View>
  );
}

function Row({ label, ok }: { label: string; ok: boolean }): React.JSX.Element {
  return (
    <View style={styles.row}>
      <Text style={styles.text}>{label}</Text>
      <Text style={[styles.badge, ok ? styles.badgeOk : styles.badgeOff]}>{ok ? 'yes' : 'no'}</Text>
    </View>
  );
}

function Toggle({ label, value, onChange }: { label: string; value: boolean; onChange: (v: boolean) => void }): React.JSX.Element {
  return (
    <View style={styles.toggle}>
      <Text style={[styles.text, styles.toggleLabel]}>{label}</Text>
      <Switch value={value} onValueChange={onChange} trackColor={{ true: '#35c08b' }} />
    </View>
  );
}

function Button({
  label,
  onPress,
  primary,
  disabled,
}: {
  label: string;
  onPress: () => void;
  primary?: boolean;
  disabled?: boolean;
}): React.JSX.Element {
  return (
    <TouchableOpacity
      style={[styles.button, primary && styles.buttonPrimary, disabled && styles.buttonDisabled]}
      onPress={onPress}
      disabled={disabled}>
      <Text style={[styles.buttonText, primary && styles.buttonTextPrimary]}>{label}</Text>
    </TouchableOpacity>
  );
}

const styles = StyleSheet.create({
  safe: { flex: 1, backgroundColor: '#0b0f14' },
  wrap: { padding: 20 },
  brand: { color: '#e6edf3', fontSize: 26, fontWeight: '700', marginBottom: 16 },
  muted: { color: '#8b98a8', marginBottom: 12, lineHeight: 20 },
  warn: { color: '#d9a441', marginVertical: 10, lineHeight: 20 },
  err: { color: '#e5534b', marginVertical: 10 },
  text: { color: '#e6edf3' },
  h2: { color: '#e6edf3', fontSize: 18, fontWeight: '600', marginBottom: 10 },
  card: { backgroundColor: '#151b23', borderColor: '#273140', borderWidth: 1, borderRadius: 12, padding: 16, marginBottom: 12 },
  row: { flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', paddingVertical: 8 },
  input: { backgroundColor: '#1c242e', color: '#e6edf3', borderColor: '#273140', borderWidth: 1, borderRadius: 8, padding: 12, marginBottom: 12 },
  button: { borderColor: '#273140', borderWidth: 1, borderRadius: 8, padding: 14, marginTop: 10, alignItems: 'center' },
  buttonPrimary: { backgroundColor: '#35c08b', borderColor: '#35c08b' },
  buttonDisabled: { opacity: 0.5 },
  buttonText: { color: '#e6edf3', fontWeight: '600' },
  buttonTextPrimary: { color: '#06231a' },
  badge: { paddingHorizontal: 10, paddingVertical: 2, borderRadius: 999, overflow: 'hidden', fontSize: 12 },
  badgeOk: { color: '#06231a', backgroundColor: '#35c08b' },
  badgeOff: { color: '#e5534b', borderColor: '#e5534b', borderWidth: 1 },
  toggle: { flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', marginBottom: 12, gap: 12 },
  toggleLabel: { flex: 1, lineHeight: 20 },
  spacer: { height: 8 },
});
