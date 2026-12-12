// The types of @sentry/core whose JSON Schemas the conformance tests check
// the SDK's envelopes against: one per envelope item the SDK sends, and the
// headers of each kind of envelope. The item types of span, log and metric
// containers are exported by the module, not by the package.
import type {
  BaseEnvelopeItemHeaders,
  CheckInEnvelope,
  ClientReportEnvelope,
  Event,
  EventEnvelope,
  LogEnvelope,
  MetricEnvelope,
  SessionEnvelope,
  StreamedSpanEnvelope,
} from '@sentry/core';

export type {
  AttachmentItem,
  CheckInItem,
  ClientReportItem,
  EventItem,
  LogContainerItem,
  MetricContainerItem,
  SessionItem,
  SpanContainerItem,
} from '@sentry/core/build/types/types/envelope';

// FeedbackEvent (an interface extending Event, its contexts an
// intersection) is beyond the generator, which makes of it a schema
// nothing matches; supplement.json adds the feedback context
export type FeedbackItem = [{ type: 'feedback' } & BaseEnvelopeItemHeaders, Event];

export type CheckInEnvelopeHeader = CheckInEnvelope[0];
export type ClientReportEnvelopeHeader = ClientReportEnvelope[0];
export type EventEnvelopeHeader = EventEnvelope[0];
export type LogEnvelopeHeader = LogEnvelope[0];
export type MetricEnvelopeHeader = MetricEnvelope[0];
export type SessionEnvelopeHeader = SessionEnvelope[0];
export type StreamedSpanEnvelopeHeader = StreamedSpanEnvelope[0];
