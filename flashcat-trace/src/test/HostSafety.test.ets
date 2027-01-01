import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { rcp } from '@kit.RemoteCommunicationKit';
import { http } from '@kit.NetworkKit';
import { SdkCore, TrackingConsent } from '@flashcatcloud/core';
import { FlashcatTrace } from '../main/ets/FlashcatTrace';
import { FlashcatHttp } from '../main/ets/FlashcatHttp';
import { TraceConfiguration } from '../main/ets/TraceConfiguration';
import { TraceInterceptor } from '../main/ets/internal/TraceInterceptor';

function requestContext(): rcp.RequestContext {
  const request: Record<string, Object> = {
    'url': { toString: (): string => 'https://api.example.com/items' } as Object,
    'method': 'GET',
    'headers': {} as Record<string, Object>
  };
  return { 'request': request } as Object as rcp.RequestContext;
}

function handler(run: () => Promise<rcp.Response>): rcp.RequestHandler {
  return { handle: (_context: rcp.RequestContext): Promise<rcp.Response> => run() } as rcp.RequestHandler;
}

/** A core whose every call throws: telemetry fails at its first step. */
function brokenCore(): SdkCore {
  const fail = (): never => {
    throw new Error('sdk failure');
  };
  return { isActive: fail, getTrackingConsent: fail, getFeature: fail, updateFeatureContext: fail } as Object as SdkCore;
}

/** A live core with the given consent; context updates are ignored. */
function coreWithConsent(consent: TrackingConsent): SdkCore {
  return {
    isActive: (): boolean => true,
    getTrackingConsent: (): TrackingConsent => consent,
    getFeature: (): null => null,
    updateFeatureContext: (): void => {}
  } as Object as SdkCore;
}

export default function traceHostSafetyTests(): void {
  describe('TraceHostSafety', (): void => {
    it('theHostsOwnRejectionPassesThroughUnchanged',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // rcp rejects with a BusinessError-like value carrying a code the host checks.
        const original: Record<string, Object> = { 'code': 1007900028, 'message': 'timeout' };
        const interceptor: TraceInterceptor = new TraceInterceptor(null, new TraceConfiguration(100));
        let caught: Object | undefined = undefined;
        try {
          await interceptor.intercept(requestContext(), handler(() => Promise.reject(original)));
        } catch (e) {
          caught = e as Object;
        }
        expect(caught === original).assertTrue();
      });

    it('aResponseTheSdkCannotMeasureStillReachesTheHost',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const response: rcp.Response = { 'statusCode': 200, 'body': null, 'headers': {} } as Object as rcp.Response;
        const interceptor: TraceInterceptor = new TraceInterceptor(null, new TraceConfiguration(100));
        const result: rcp.Response =
          await interceptor.intercept(requestContext(), handler(() => Promise.resolve(response)));
        expect(result === response).assertTrue();
      });

    it('aTelemetryFailureNeverStopsTheRequest',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const response: rcp.Response = { 'statusCode': 200, 'headers': {} } as Object as rcp.Response;
        const interceptor: TraceInterceptor = new TraceInterceptor(brokenCore(), new TraceConfiguration(100));
        let sent: boolean = false;
        const result: rcp.Response = await interceptor.intercept(requestContext(), handler(() => {
          sent = true;
          return Promise.resolve(response);
        }));
        expect(sent).assertTrue();
        expect(result === response).assertTrue();
      });

    it('flashcatHttpPassesTheRequestErrorThroughUnchanged',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // @kit.NetworkKit rejects with a BusinessError-like value whose code the host checks.
        const original: Record<string, Object> = { 'code': 2300028, 'message': 'timeout' };
        const kit: Record<string, Object> = http as Object as Record<string, Object>;
        const realCreate: Object = kit['createHttp'];
        kit['createHttp'] = (): Object => {
          return {
            request: (): Promise<Object> => Promise.reject(original),
            destroy: (): void => {}
          } as Object;
        };
        const options: http.HttpRequestOptions = { method: http.RequestMethod.GET };
        let caught: Object | undefined = undefined;
        try {
          await FlashcatHttp.request('https://api.example.com/items', options);
        } catch (e) {
          caught = e as Object;
        } finally {
          kit['createHttp'] = realCreate;
        }
        expect(caught === original).assertTrue();
        expect(options.header === undefined).assertTrue();
      });

    it('flashcatHttpReportsTheNetworkKitsReasonOnTheResource',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // The BusinessError the kit rejects with is not an Error instance: its message and code
        // must still reach the failed resource, not a generic reason.
        const sent: Array<Record<string, Object>> = [];
        const rum: Record<string, Object> = {
          sendEvent: (event: Record<string, Object>): void => {
            sent.push(event);
          }
        };
        const core: SdkCore = {
          isActive: (): boolean => true,
          getTrackingConsent: (): TrackingConsent => TrackingConsent.GRANTED,
          getFeature: (name: string): Object | null => name === 'rum' ? rum : null,
          updateFeatureContext: (): void => {}
        } as Object as SdkCore;
        const kit: Record<string, Object> = http as Object as Record<string, Object>;
        const realCreate: Object = kit['createHttp'];
        kit['createHttp'] = (): Object => {
          return {
            request: (): Promise<Object> => Promise.reject({ 'code': 2300028, 'message': 'timeout' } as Object),
            destroy: (): void => {}
          } as Object;
        };
        try {
          FlashcatTrace.enable(new TraceConfiguration(100), core);
          try {
            await FlashcatHttp.request('https://api.example.com/items', { method: http.RequestMethod.GET });
          } catch (_e) {
            // the host's own error; asserted elsewhere
          }
        } finally {
          kit['createHttp'] = realCreate;
          FlashcatTrace.enable(new TraceConfiguration(100), coreWithConsent(TrackingConsent.PENDING));
        }
        const failed: Array<Record<string, Object>> = sent.filter(
          (e: Record<string, Object>): boolean => e['type'] === 'network_request_failed');
        expect(failed.length).assertEqual(1);
        expect(failed[0]['message']).assertEqual('timeout (code 2300028)');
      });

    it('aCleanupFailureNeverReplacesTheHostsResponse',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const response: Record<string, Object> = { 'responseCode': 200, 'result': 'ok', 'header': {} };
        const kit: Record<string, Object> = http as Object as Record<string, Object>;
        const realCreate: Object = kit['createHttp'];
        kit['createHttp'] = (): Object => {
          return {
            request: (): Promise<Object> => Promise.resolve(response),
            destroy: (): void => {
              throw new Error('destroy failed');
            }
          } as Object;
        };
        let result: Object | undefined = undefined;
        try {
          result = await FlashcatHttp.request('https://api.example.com/items', {});
        } finally {
          kit['createHttp'] = realCreate;
        }
        expect(result === response).assertTrue();
      });

    it('noTraceHeadersAnywhereUnlessHostsAreConfigured',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        try {
          FlashcatTrace.enable(new TraceConfiguration(100, []), coreWithConsent(TrackingConsent.GRANTED));
          expect(Object.keys(FlashcatTrace.getHeaders()).length).assertEqual(0);
          expect(Object.keys(FlashcatTrace.getHeaders('https://api.example.com/a')).length).assertEqual(0);
          // Negative control: a configured host gets them.
          FlashcatTrace.enable(new TraceConfiguration(100, ['api.example.com']), coreWithConsent(TrackingConsent.GRANTED));
          expect(FlashcatTrace.getHeaders('https://api.example.com/a')['traceparent'] !== undefined).assertTrue();
        } finally {
          // Leave no granted core behind for the other test files.
          FlashcatTrace.enable(new TraceConfiguration(100), coreWithConsent(TrackingConsent.PENDING));
        }
      });

    // The SDK starts a new trace only when the request carries no traceparent. A tracestate left on
    // such a request describes another trace, and W3C requires it to be discarded.
    it('theRcpInterceptorReplacesATracestateThatHasNoTraceparent',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const interceptor: TraceInterceptor = new TraceInterceptor(coreWithConsent(TrackingConsent.GRANTED),
          new TraceConfiguration(100, ['api.example.com']));
        const response: rcp.Response = { 'statusCode': 200, 'headers': {} } as Object as rcp.Response;
        const context: rcp.RequestContext = requestContext();
        const headers: Record<string, Object> = context.request.headers as Object as Record<string, Object>;
        headers['TraceState'] = 'foo=bar,dd=s:0;o:rum,not valid';
        await interceptor.intercept(context, handler(() => Promise.resolve(response)));
        expect(`${headers['traceparent']}`.endsWith('-01')).assertTrue();
        expect(headers['TraceState']).assertEqual('dd=s:1;o:rum');
        expect(headers['tracestate'] === undefined).assertTrue();

        // Negative control: a request that belongs to a trace keeps both headers as they are.
        const traced: rcp.RequestContext = requestContext();
        const own: Record<string, Object> = traced.request.headers as Object as Record<string, Object>;
        own['traceparent'] = '00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01';
        own['tracestate'] = 'foo=bar';
        await interceptor.intercept(traced, handler(() => Promise.resolve(response)));
        expect(own['traceparent']).assertEqual('00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01');
        expect(own['tracestate']).assertEqual('foo=bar');
      });

    it('flashcatHttpReplacesATracestateThatHasNoTraceparent',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const sent: Array<Record<string, Object>> = [];
        const kit: Record<string, Object> = http as Object as Record<string, Object>;
        const realCreate: Object = kit['createHttp'];
        kit['createHttp'] = (): Object => {
          return {
            request: (_url: string, options: http.HttpRequestOptions): Promise<Object> => {
              sent.push(options.header as Record<string, Object>);
              return Promise.resolve({ 'responseCode': 200, 'result': 'ok', 'header': {} } as Object);
            },
            destroy: (): void => {}
          } as Object;
        };
        const stale: Record<string, Object> = { 'TraceState': 'foo=bar,not valid' };
        const own: Record<string, Object> = {
          'traceparent': '00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01', 'tracestate': 'foo=bar'
        };
        try {
          FlashcatTrace.enable(new TraceConfiguration(100, ['api.example.com']), coreWithConsent(TrackingConsent.GRANTED));
          await FlashcatHttp.request('https://api.example.com/items', { header: stale });
          await FlashcatHttp.request('https://api.example.com/items', { header: own });
        } finally {
          kit['createHttp'] = realCreate;
          FlashcatTrace.enable(new TraceConfiguration(100), coreWithConsent(TrackingConsent.PENDING));
        }
        expect(`${sent[0]['traceparent']}`.endsWith('-01')).assertTrue();
        expect(sent[0]['TraceState']).assertEqual('dd=s:1;o:rum');
        expect(sent[0]['tracestate'] === undefined).assertTrue();
        // The host's own options are not written to.
        expect(stale['TraceState']).assertEqual('foo=bar,not valid');
        // Negative control: a request that belongs to a trace keeps both headers as they are.
        expect(sent[1]['traceparent']).assertEqual('00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01');
        expect(sent[1]['tracestate']).assertEqual('foo=bar');
      });

    it('closingAResourceWithNoKeyIsANoOp',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        let threw: boolean = false;
        try {
          FlashcatTrace.stopTracedResource(null as Object as string, 200, 0);
          FlashcatTrace.failTracedResource(undefined as Object as string, 'x');
        } catch (_e) {
          threw = true;
        }
        expect(threw).assertFalse();
      });

    it('enableBeforeInitializeIsANoOp',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        let threw: boolean = false;
        try {
          FlashcatTrace.enable(new TraceConfiguration(100));
        } catch (_e) {
          threw = true;
        }
        expect(threw).assertFalse();
      });
  });
}
