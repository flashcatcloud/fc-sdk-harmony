import { SdkCore, FlashcatContext } from '@flashcatcloud/core';
import { util } from '@kit.ArkTS';
import { VitalsUpdateFrequency, parseVitalsUpdateFrequency } from '../../VitalsUpdateFrequency';

export const DEFAULT_TTL_SECONDS: number = 300;
// Covers the 16 KiB custom budget, the response envelope, and JSON escaping
// when custom is stored as a string. Bound both network input and local reads.
export const MAX_CONFIG_BYTES: number = 64 * 1024;

/**
 * The values one configuration response carried. `null` means the console did
 * not set that knob, so whatever was passed to init keeps applying — an absent
 * knob and a knob set to zero are different answers, and collapsing them would
 * silently switch a customer's collection off.
 */
export class RemoteConfigValues {
  readonly sessionSampleRate: number | null;
  readonly version: number | null;
  /** Raw JSON object string of the console's custom bag, delivered verbatim. */
  readonly custom: string | null;
  /** Validator echoed back as If-None-Match, quoted exactly as the server sent it. */
  readonly etag: string | null;
  readonly ttlSeconds: number;
  readonly refreshOnForeground: boolean;
  readonly sessionOnError: boolean | null;
  readonly vitalsUpdateFrequency: VitalsUpdateFrequency | null;
  readonly sessionReplayOnError: boolean | null;

  constructor(
    sessionSampleRate: number | null,
    version: number | null = null,
    custom: string | null = null,
    etag: string | null = null,
    ttlSeconds: number = DEFAULT_TTL_SECONDS,
    refreshOnForeground: boolean = false,
    sessionOnError: boolean | null = null,
    vitalsUpdateFrequency: VitalsUpdateFrequency | null = null,
    sessionReplayOnError: boolean | null = null
  ) {
    this.sessionSampleRate = sessionSampleRate;
    this.version = version;
    this.custom = custom;
    this.etag = etag;
    this.ttlSeconds = ttlSeconds;
    this.refreshOnForeground = refreshOnForeground;
    this.sessionOnError = sessionOnError;
    this.vitalsUpdateFrequency = vitalsUpdateFrequency;
    this.sessionReplayOnError = sessionReplayOnError;
  }
}

/**
 * The configuration a session was drawn under: the rate actually used at the
 * draw (the console's where it set one, the init value where it did not, the
 * hook's where it overrode both), whether `sessionOnError` kept the sessions the
 * rate missed, and the settings version they came from. Events carry these
 * instead of the init values, so an audit lines up with the draw that kept the
 * session — a session is never re-judged, so the metadata must come from its
 * creation, not from whatever has arrived since.
 */
export class DrawnConfiguration {
  /** 0 when no configuration was ever fetched. */
  readonly version: number;
  readonly sessionSampleRate: number;
  readonly sessionOnError: boolean;
  readonly sessionReplayOnError: boolean;

  constructor(version: number, sessionSampleRate: number, sessionOnError: boolean = false,
    sessionReplayOnError: boolean = false) {
    this.version = version;
    this.sessionSampleRate = sessionSampleRate;
    this.sessionOnError = sessionOnError;
    this.sessionReplayOnError = sessionReplayOnError;
  }
}

const FIELD_RATE: string = 'rate';
const FIELD_VERSION: string = 'version';
const FIELD_CUSTOM: string = 'custom';
const FIELD_ETAG: string = 'etag';
const FIELD_TTL: string = 'ttl';
const FIELD_REFRESH_ON_FOREGROUND: string = 'refresh_on_foreground';
const FIELD_SESSION_ON_ERROR: string = 'session_on_error';
const FIELD_VITALS_UPDATE_FREQUENCY: string = 'vitals_update_frequency';
const FIELD_SESSION_REPLAY_ON_ERROR: string = 'session_replay_on_error';
/**
 * Which fields the entry was written with. An entry written by an SDK that did
 * not read every field this one reads carries a validator for a response this
 * SDK has never seen: its values are kept, its validator is not, so the next
 * request asks for the whole body. Format 2 added `session_on_error`, format 3
 * `vitals_update_frequency`, format 4 `session_replay_on_error`.
 */
const FIELD_FORMAT: string = 'format';
const RECORD_FORMAT: number = 4;
const MAX_RATE: number = 100;

/**
 * Keeps the console's configuration across launches. Feature modules get no
 * HarmonyOS Context of their own, so the bytes go through the core's settings
 * store; everything above that line is this module's business.
 *
 * Storage that cannot be read is not an error state: the SDK simply runs on the
 * values the app was initialised with.
 */
export class RemoteConfigStore {
  private readonly core: SdkCore;
  private readonly storeKey: string;

  constructor(core: SdkCore, storeKey: string) {
    this.core = core;
    this.storeKey = storeKey;
  }

  /** What the last readable response left here, or null before the first one. */
  read(): RemoteConfigValues | null {
    const serialized: string | null = this.core.readSetting(this.valuesKey());
    if (serialized === null) {
      return null;
    }
    return RemoteConfigStore.parseValues(serialized);
  }

  /**
   * Replaces what is stored with what the response carried. A knob the response
   * omitted is dropped rather than left behind, so turning a knob off in the
   * console really does hand it back to the value the app was initialised with.
   * Returns false when the entry exceeds the budget, leaving the old entry
   * intact. Persistence itself remains best-effort through the core.
   */
  write(values: RemoteConfigValues): boolean {
    if ((values.custom !== null && !RemoteConfigStore.isWithinSizeLimit(values.custom))
      || (values.etag !== null && !RemoteConfigStore.isWithinSizeLimit(values.etag))) {
      return false;
    }
    const record: Record<string, Object> = {};
    if (values.sessionSampleRate !== null) {
      record[FIELD_RATE] = values.sessionSampleRate;
    }
    // Kept even when no rates resolved — that is what "remote configuration is
    // off, use your own settings" looks like — so the console can still see
    // this client is up to date with the change that turned them off.
    if (values.version !== null) {
      record[FIELD_VERSION] = values.version;
    }
    if (values.custom !== null) {
      record[FIELD_CUSTOM] = values.custom;
    }
    if (values.etag !== null) {
      record[FIELD_ETAG] = values.etag;
    }
    if (values.sessionOnError !== null) {
      record[FIELD_SESSION_ON_ERROR] = values.sessionOnError;
    }
    if (values.vitalsUpdateFrequency !== null) {
      record[FIELD_VITALS_UPDATE_FREQUENCY] = values.vitalsUpdateFrequency;
    }
    if (values.sessionReplayOnError !== null) {
      record[FIELD_SESSION_REPLAY_ON_ERROR] = values.sessionReplayOnError;
    }
    record[FIELD_TTL] = values.ttlSeconds;
    record[FIELD_REFRESH_ON_FOREGROUND] = values.refreshOnForeground;
    record[FIELD_FORMAT] = RECORD_FORMAT;
    const serialized: string = JSON.stringify(record);
    if (!RemoteConfigStore.isWithinSizeLimit(serialized)) {
      return false;
    }
    this.core.writeSetting(this.valuesKey(), serialized);
    return true;
  }

  /**
   * The console's custom bag, decoded. A body we cannot parse reads as nothing
   * published rather than as an error: the bag is application-defined, and no
   * rate or decision of ours depends on it.
   */
  static decodeCustom(raw: string | null): Record<string, Object> | null {
    if (raw === null) {
      return null;
    }
    return RemoteConfigStore.parseObject(raw);
  }

  /** Which version the stored values came from, or null before the first answer.
   * Sent on the next request as `applied_version`. Nothing reads it today — the
   * console works out how far a change has reached from the `rc_version` the
   * sessions themselves carry — but it costs one query parameter and it is the
   * only signal a client that never draws a kept session could ever send. */
  appliedVersion(): number | null {
    const values: RemoteConfigValues | null = this.read();
    return values === null ? null : values.version;
  }

  private valuesKey(): string {
    return `${this.storeKey}.values`;
  }


  /**
   * Identifies whose configuration this is. It covers everything that can
   * change the answer — which host is asked, which application, which service,
   * in which environment — so two applications on one device never read each
   * other's values.
   *
   * The app version is deliberately left out. An installed app runs one version
   * at a time, and keying on it would discard the stored values on every app
   * upgrade, putting the first session after the upgrade on the init values
   * with no settings version to report. The previous release's settings are the
   * better answer until the new fetch is stored over them.
   *
   * The SDK version is deliberately left out: including it would discard the
   * stored values on every SDK upgrade and put the first session after an
   * upgrade back on the init values. The storage FORMAT version lives in the
   * prefix instead, so only a real format change orphans the cache. A field
   * added to the entry is not one: the entry's own `format` field retires the
   * validator while the values stay in force.
   */
  static buildStoreKey(context: FlashcatContext, host: string, applicationId: string): string {
    const parts: string[] = [
      RemoteConfigStore.hostOf(host), applicationId, context.service, context.env
    ];
    return `_fc_rc_1_${parts.join('|')}`;
  }

  private static hostOf(url: string): string {
    const schemeEnd: number = url.indexOf('://');
    const afterScheme: string = schemeEnd >= 0 ? url.substring(schemeEnd + 3) : url;
    const pathStart: number = afterScheme.indexOf('/');
    return pathStart >= 0 ? afterScheme.substring(0, pathStart) : afterScheme;
  }

  private static parseValues(serialized: string): RemoteConfigValues | null {
    const record: Record<string, Object> | null = RemoteConfigStore.parseObject(serialized);
    if (record === null) {
      return null;
    }
    const ttl: number | null = RemoteConfigStore.intOf(record[FIELD_TTL]);
    const hasRefreshSettings: boolean = ttl !== null && ttl > 0
      && typeof record[FIELD_REFRESH_ON_FOREGROUND] === 'boolean'
      && RemoteConfigStore.intOf(record[FIELD_FORMAT]) === RECORD_FORMAT;
    // A validator can only be reused with the whole state it validates. If
    // refresh settings are missing, or the entry predates a field this SDK
    // reads, keep the rates but ask for a full body.
    return new RemoteConfigValues(
      RemoteConfigStore.rateOf(record[FIELD_RATE]),
      RemoteConfigStore.intOf(record[FIELD_VERSION]),
      RemoteConfigStore.stringOf(record[FIELD_CUSTOM]),
      hasRefreshSettings ? RemoteConfigStore.stringOf(record[FIELD_ETAG]) : null,
      ttl !== null && ttl > 0 ? ttl : DEFAULT_TTL_SECONDS,
      record[FIELD_REFRESH_ON_FOREGROUND] === true,
      RemoteConfigStore.switchOf(record[FIELD_SESSION_ON_ERROR]),
      parseVitalsUpdateFrequency(record[FIELD_VITALS_UPDATE_FREQUENCY]),
      RemoteConfigStore.switchOf(record[FIELD_SESSION_REPLAY_ON_ERROR])
    );
  }

  /** Reads a JSON object, or null for anything that is not one — including a
   * body that is not JSON at all. Shared with the controller: the endpoint's
   * body and this store's own entries need exactly the same tolerance. */
  static parseObject(serialized: string): Record<string, Object> | null {
    try {
      if (!RemoteConfigStore.isWithinSizeLimit(serialized)) {
        return null;
      }
      const value: Object = JSON.parse(serialized) as Object;
      if (typeof value !== 'object' || value === null || Array.isArray(value)) {
        return null;
      }
      return value as Record<string, Object>;
    } catch (_e) {
      return null;
    }
  }

  private static isWithinSizeLimit(value: string): boolean {
    // Reject large strings before allocating an encoding buffer. The second
    // check counts UTF-8 bytes, so multibyte values cannot bypass the budget.
    return value.length <= MAX_CONFIG_BYTES
      && new util.TextEncoder().encodeInto(value).byteLength <= MAX_CONFIG_BYTES;
  }

  /** An out-of-range rate is treated as absent rather than clamped: a rate we
   * cannot trust is not a rate to sample a customer's traffic with. */
  private static rateOf(value: Object | undefined): number | null {
    if (typeof value !== 'number' || Number.isNaN(value) || value < 0 || value > MAX_RATE) {
      return null;
    }
    return value as number;
  }

  private static switchOf(value: Object | undefined): boolean | null {
    return typeof value === 'boolean' ? value as boolean : null;
  }

  private static intOf(value: Object | undefined): number | null {
    if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 0) {
      return null;
    }
    return value as number;
  }

  private static stringOf(value: Object | undefined): string | null {
    return typeof value === 'string' && (value as string).length > 0 ? value as string : null;
  }
}
