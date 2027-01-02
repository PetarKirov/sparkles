# How `sparkles:rhi` is built

This page explains the choices in `sparkles:rhi`'s device, memory, queue and command
code that its source does not make obvious.

## One function decides what a failed call means

`vkQueueSubmit2` can fail while another thread is reading the counter the
submission signals. That thread may see the value reached and free what the
work used. So two threads each hold half of the truth, and they must agree.

Two words settle it. The timeline keeps the greatest value any observation has
read, and the device keeps its loss mark. An observation raises the first and
then reads the second. A failed submission sets the second and then reads the
first. Both sides are sequentially consistent, so at least one sees the other:
either the submission learns that its point was reached and counts as accepted,
or the observation learns of the loss and reports nothing.

Both halves live in `sparkles.rhi.observation`, as `judge` and `settle`. Every
counter the driver returns goes through the first and every submission ends in
the second. They are templates over `sparkles:base`'s platform policy, so the
tests explore these very functions on its interleaving model, in every order,
instead of a copy that could drift.

## A counter can lie

After a loss a driver may return any counter. The timeline therefore also keeps
the greatest value ever handed to the driver, and a counter above it is a loss.
Comparing the two needs care: the driver's calls are not the library's atomics,
so nothing orders them but a fence. The submitting side stores the bound and
then issues a full fence before the native call. The reading side reads the
counter and then issues an acquire fence before it loads the bound. Without the
second fence an Arm CPU may load the bound first, and a healthy device is then
declared lost.

`sparkles:base`'s platforms have no fence, so `sparkles.rhi.fence` adds one to
any of them. The model has none either. Its scenario asks a logging platform
which pairs of operations the library's fences separate, and explores the rest
in both orders, so removing a fence from the library makes the test fail.

A successful wait proves nothing by itself for the same reason. `waitTimeline`
reads the counter after the driver returns, and `waitIdle` reads every
timeline's.

## A wait notices a loss on another thread

A wait without a limit must end when another thread sees the device lost, and
no Vulkan call wakes a waiter for that. The library waits in slices of 20 ms
and looks at the loss mark between them. A point that is reached still ends the
wait at once; only the news of a loss can be late, by one slice.

## Objects have two halves

On a lost device the GPU may still be writing. A destroy must succeed then
without waiting, and must not release anything the GPU can reach. So every
object has a host part, freed at once, and a native part, which a lost device
queues until `waitIdle` proves the drain. The native part is allocated with the
object and carries its own list link, so no destroy can fail for memory. Under
quarantine the list is dropped and the native objects stay for the rest of the
process.

The host part has its own danger: a thread woken by the loss still runs through
the timeline it waited for. So an object that another thread's call may read
counts the calls inside it, and its destruction waits for them. Those calls
return promptly on a lost device, and on a live one there are none.

The order matters. A call first counts itself into everything it names and only
then reads the loss mark. A destruction then either finds the count and waits,
or came first, and the call finds the loss. The other way around, a call that
had found the device live could go on with an object destroyed before it was
counted. So a call has one way in, `enter` in `sparkles.rhi.vulkan.state`, which
does both in that order and hands back what the mark read. Counting by any other
way does not compile.

| Object                                                          | Calls that read its host part                              | Count                                                                 |
| --------------------------------------------------------------- | ---------------------------------------------------------- | --------------------------------------------------------------------- |
| timeline                                                        | `submit` (signals, waits), `waitTimeline`, `queryTimeline` | yes                                                                   |
| command pool                                                    | `submit`, through its buffers                              | yes                                                                   |
| command pool                                                    | recording, `beginCommands`, resets and reservations        | no: one thread at a time uses a pool, its destruction included        |
| texture heap                                                    | `createTexture`                                            | yes                                                                   |
| texture                                                         | `createRenderView`                                         | yes                                                                   |
| texture, render view, descriptor heap, PSO, depth-stencil state | recording                                                  | yes                                                                   |
| texture, descriptor heap                                        | descriptor writes and copies                               | yes                                                                   |
| command pool                                                    | `readTimestamp`, through its buffer                        | yes                                                                   |
| GPU heap                                                        | none: `range` and commands use the value and addresses     | no                                                                    |
| device, queues                                                  | every call                                                 | no: `destroyDevice` and `waitIdle` are for a program that has stopped |

A command that names objects can meet the destruction of one on another thread
of a lost device. So each starts in `naming`, which counts into all of them, a
render pass's nine views included, and only then reads the mark. That takes no
lock. A command copies the native handles it needs into the recording, and a
`submit` then has nothing but its timelines and pools to count.

## What is locked

Recording takes no lock. Submitting to a queue takes none for the queue either,
since one thread uses a queue at a time. Queue zero will take one once
presentation shares it between threads, and the code already does when a queue
is marked serialized.

One more lock guards the device's own lists: its timelines, the releases a lost
device defers, and who waits for which value. It is short, and these calls take
it:

- creating or destroying a timeline, and quarantining the device;
- a `submit` that names waits, or one whose value is far past a pending wait;
- on a lost device, each destruction, and each creation that fails with
  something native already made.

Whoever waits for a lock blocks its thread, so that no other fiber of it enters
the library meanwhile. Each of these calls therefore pins its caller from its
first line, and the function that takes a lock asks for the pin as an argument:
a path that forgets it does not compile.

## How far a value may jump

Vulkan limits how far a signal may be from the counter and from every wait that
is still pending. The second half needs to know the lowest value waited for. A
list of waits could grow without a limit, so each timeline keeps two groups of
them, each with its lowest value and the last submission of every queue. A group
goes once those submissions have completed.

Nothing past the limit is accepted. Some values within it are refused, because
the host asks the driver whether a group has completed only once a value would
go more than half the limit past the lowest wait. Until it has seen that, a wait
long served still counts. In the worst case nobody has looked at a timeline for
half the limit, and only the other half is left to jump. That is about 2^30 on a
driver with the least limit Vulkan allows.

## Where the tests stand before the driver

Every native call of a device goes through one function, `native` in
`sparkles.rhi.vulkan.state`. In a test build it first asks the hooks, which can
fail the call, answer it, write it down, or hold it at a gate while another
thread acts. A program that is wrong on purpose is taken there, as data, and
never reaches a driver. What is taken is the structure the driver would have
been given, semaphores and stage masks included, and not what the program
asked for. A model of what the contract orders judges it, so a wait the
library loses on the way is a race the test sees. Images, buffers, the memory
they are bound to, the start of a timeline and a device's queues are kept the
same way.

Each place where the library reads the loss mark has a name, and a test can have
the device lost or quarantined just before or just after it. That works under
the lock over the device's lists too.

A test that hangs ends by itself. The device a test opens comes with an alarm,
which after a minute names the test and ends the process, so that the
runner can report it. A test that fails while a thread of its own is held
before the driver lets that thread go, so that the process can end.

## A buffer past the reservation

`beginCommands` cannot return null, and a pool holds no state for one buffer
more. So past the reservation it hands out the pool's overflow buffer, every
time the same. It is no recording and has no phase: commands vanish in it, each
`end` gives `outOfMemory`, and a submission may name it twice. A submission looks
at all its arguments before the error of any buffer, so a program's mistake is
not hidden by a shortage. A buffer that began and failed is the other kind. It
has a phase, which is looked at before its error.

## A pass begins anew

Vulkan keeps a command buffer's dynamic state from one render pass to the next,
and Metal starts each pass with its own. So `beginRenderPass` sets everything a
pass may rely on, in every segment of a suspended pass too, and a call that sets
such state outside a pass does nothing. A draw never depends on what an earlier
pass left.

For the same reason each draw and dispatch pushes its root, a null one included.
Skipping a null root would leave the previous one in place, and a shader that
reads it by mistake would work by accident.

## An empty command is none

A draw of no vertices, a dispatch of no groups and a copy of no bytes get every
check a full one gets, and then the library records nothing: no native call, no
room taken from the reservation, no access a barrier would have to order.

An indirect draw may count zero indices on the GPU, which the library cannot
see. Its index range may then be empty, and Vulkan accepts no empty range. So
each device keeps one small heap of its own to bind in its place, made when the
device opens, because recording may not allocate. `maxLiveHeaps` is therefore
one less than the driver allows.

## A slot is written whole

`writeTextureDescriptor` has the driver write into a buffer of its own, and
copies the bytes into the heap only once that succeeded. A failed write
therefore leaves the slot as it was. Each heap also keeps its bytes in ordinary
memory: what the GPU reads is often memory that the CPU reads slowly, and a copy
of slots must read its source. No two slots share anything, so threads may write
their own slots at the same time without a lock.

## First use names one stage

`initializeTexture` counts as a transfer write, and its native barrier waits for
the transfer stage and nothing else. It would be easy to make it wait for
everything and hide a barrier that the program forgot. As it is,
synchronization validation reports the missing one on every driver.

## What is left for later

The access records feed only the tests today; the debug mode will read the same
ones. `readsRoot` of a pipeline is for it too: nothing in the library looks at
it yet.
