# Upgrading from Sentry::SDK 1.x to 2.0

2.0 reworks most of the SDK to follow Sentry's current protocol and the
behavior of the official SDKs. Some of that changes what your application
sends to Sentry or how you configure the SDK, so read this guide before you
upgrade.

This guide is completed before the 2.0.0 release; until then the `{{$NEXT}}`
section of [Changes](Changes) lists every incompatible change with its
migration step.
