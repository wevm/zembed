# Supplying time and randomness

The Web and Node images accept `sandbox.clock` with `wall()` and `monotonic()` callbacks that return milliseconds. Use wall time for dates and monotonic time for elapsed intervals.

Supply `sandbox.random.number()` for numeric draws and `sandbox.random.bytes(length)` for byte requests. Keep the sources separate. A numeric generator is not a substitute for cryptographic bytes.

For repeatable recovery, keep the sequence of observations with the application journal. Resume from the matching position. A snapshot cannot rewind an external clock or provider.

> **Scope**
>
> A narrower set of access grants does not replace the runtime’s clock or random callbacks. Keep a provider’s journal scoped to the run.
