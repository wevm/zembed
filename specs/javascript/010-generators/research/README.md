# Generator suspension across changes in caller depth

One function starts a generator. A second function resumes it inside a deeper chain of calls.
If the generator throws after `yield`, its catch handler still needs the same operands even
though the caller now occupies more slots.

## Save positions relative to the activation

Pinning the old stack until the generator finishes keeps absolute indices valid but retains
the old caller. Copying only the yielded value leaves no record of the generator's handlers.
Instead, save the live activation and express handler positions relative to its base.

The same storage can serve an async function. The rules for choosing the next input differ:
a generator accepts `next`, `return` or `throw`, while an async function resumes from a
settlement. Sharing frame storage need not couple the two scheduling rules.

For an async generator, the request queue belongs to the generator. A realm-wide map with
strong keys can keep every discarded generator alive even after its last request settles.

## Evidence

The [activation change](https://github.com/wevm/zembed/commit/8792526) separated frame
storage from promise jobs. [Activation.move](../../018-cells/lean/Execution.lean) proves
the modeled change of base. `Activation.first` assumes that the activation owns its handlers.
Neither theorem establishes delegation behavior.

Run `zig build jsdiff -Djscase=async-gen-discarded` for the [queue lifetime case](../../../../tests/js/async.js).
It resumes 200,000 generators and tries three invalid receivers. Run `zig build migration`
for a [generator with a handler](../../../../tests/migration/main.zig) across a host wait.
These checks distinguish memory retention from incorrect handler placement.
