# Generator suspension across changes in caller depth

One function starts a generator. A second function resumes it inside a deeper chain of calls.
If the generator throws after `yield`, its catch handler still needs the same operands even
though the caller now occupies more slots.

In this example, the catch slot moves from 13 to 33 while the handler
keeps its distance from the frame base.

```text
Generator body: try { return yield 7 } catch (e) { return e + 1 }

First caller: g.next()                       base 10, catch slot 13
    |
    v
Saved activation: [resume after yield | registers | catch at 13 - 10 = 3]
    |
    +-- caller receives { value: 7, done: false }
    |
    v
Deeper caller: restore at base 30            catch slot 30 + 3 = 33
    |
    +-- g.next(4)  --> yield returns 4      --> { value: 4, done: true }
    |
    +-- g.throw(4) --> catch at 33, e = 4   --> { value: 5, done: true }
```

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
for a [generator with a handler](https://github.com/wevm/zembed/blob/v0.46.1/tests/migration/main.zig) across a host wait.
These checks distinguish memory retention from incorrect handler placement.

The realm-wide queue table actually exhausted the predecessor's heap on that workload.
Removing a queue only on completion would still retain a generator abandoned at `yield`.
The consumer need never ask for another result.

The alternative of adding a private field on first use had a different problem. A program
can freeze a generator before its first request. The predecessor's reference engines refused
that late installation. An internal slot ties the queue to the generator from construction
without requiring a later property definition (`c4c08d96`, `DECISIONS.md`, lines 580–590).
