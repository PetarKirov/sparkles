/** Typed failures at the native-window/Vulkan boundary. */
module sparkles.vulkan_wsi.error;

import sparkles.base.expected : Expected, err, ok;

import sparkles.vulkan : describeResult, VkResult;
import sparkles.base.buffer : InlineBuffer;
import sparkles.wsi : BackendKind;

@safe:

enum VulkanWsiErrorKind : ubyte
{
    unsupported,
    mismatchedHandles,
    loaderUnavailable,
    missingExtension,
    incompleteDispatch,
    noPresentDevice,
    vulkanFailure,
}

enum VulkanWsiOperation : ubyte
{
    none,
    planSurface,
    load,
    createInstance,
    createSurface,
    selectDevice,
    createDevice,
    querySurface,
}

struct VulkanWsiError
{
    VulkanWsiErrorKind kind;
    VulkanWsiOperation operation;
    BackendKind backend;
    VkResult vkResult;
    InlineBuffer!(char, 128) diagnostic;
}

struct VulkanWsiExpectedHook
{
    static immutable bool enableDefaultConstructor = false;

    static void onAccessEmptyValue(E)(E error) pure nothrow @nogc
        => assert(false, "accessed the value of an error VulkanWsiResult");
}

alias VulkanWsiResult(T = void) =
    Expected!(T, VulkanWsiError, VulkanWsiExpectedHook);

/// Why a $(LREF PresentationResult) failed, where a program answers the
/// reasons differently.
enum PresentationFault : ubyte
{
    /// A native call failed; `PresentationError.result` is what it returned.
    nativeCall,
    /// The window system's connection is not lent (`requiresBorrow`), and
    /// nothing was called.
    notLent,
    noFormat,    /// the surface offers no format
    unsupportedMode, /// the surface does not offer the present mode asked for
    noArea,      /// the surface has no area: a minimised window
    noImages,    /// the swapchain reports no images
    recording,   /// the program's `record` failed with an error of its own
}

/**
A failure of the commands, the frame synchronization, the swapchain or the
presenter: why, what the native call returned, and a text that says both.
Context and native-surface failures are the structured $(LREF VulkanWsiError)
above.
*/
struct PresentationError
{
    PresentationFault fault; ///
    /// What the failed call returned, for `PresentationFault.nativeCall`:
    /// a lost surface, a window in use, no memory and a lost device ask for
    /// different answers. `VK_SUCCESS` for every other fault.
    VkResult result = VkResult.VK_SUCCESS;
    string message; /// for a log, the failed call named

    string toString() const pure nothrow @nogc => message;
}

/// ditto
alias PresentationResult(T = void) = Expected!(T, PresentationError);

/// A success.
PresentationResult!T presentationOk(T)(T value) => ok!PresentationError(value);

/// ditto
PresentationResult!void presentationOk() pure nothrow @nogc => ok!PresentationError();

/// The failure of the native call `command`, which returned `result`.
PresentationResult!T presentationErr(T = void)(string command, VkResult result) nothrow
    => err!T(PresentationError(PresentationFault.nativeCall, result,
        command ~ ": " ~ describeResult(result)));

/// A failure that is no native call's.
PresentationResult!T presentationErr(T = void)(PresentationFault fault, string message)
    pure nothrow @nogc
in (fault != PresentationFault.nativeCall)
    => err!T(PresentationError(fault, VkResult.VK_SUCCESS, message));

/// ditto
@("vulkan_wsi.error.presentationErrorKeepsTheNativeResult")
nothrow unittest
{
    auto lost = presentationErr!int("vkCreateSwapchainKHR", VkResult.VK_ERROR_SURFACE_LOST_KHR);
    assert(lost.error.fault == PresentationFault.nativeCall);
    assert(lost.error.result == VkResult.VK_ERROR_SURFACE_LOST_KHR);
    assert(lost.error.message[0 .. 22] == "vkCreateSwapchainKHR: ");
    auto minimised = presentationErr(PresentationFault.noArea, "no area");
    assert(minimised.error.result == VkResult.VK_SUCCESS && minimised.error.toString == "no area");
}

VulkanWsiResult!T vulkanWsiOk(T)(auto ref T value)
{
    import core.lifetime : forward;

    return ok!(VulkanWsiError, VulkanWsiExpectedHook)(forward!value);
}

VulkanWsiResult!void vulkanWsiOk() pure nothrow @nogc
    => ok!(VulkanWsiError, VulkanWsiExpectedHook)();

VulkanWsiResult!T vulkanWsiErr(T)(VulkanWsiError error) pure nothrow @nogc
    => err!(T, VulkanWsiExpectedHook)(error);

VulkanWsiError vulkanWsiError(VulkanWsiErrorKind kind,
    VulkanWsiOperation operation, BackendKind backend,
    VkResult result = VkResult.VK_SUCCESS,
    scope const(char)[] diagnostic = null) pure nothrow @nogc
{
    VulkanWsiError error = VulkanWsiError(kind, operation, backend, result);
    if (!error.diagnostic.assign(diagnostic))
    {
        // The fallback text fits the inline capacity by construction.
        const assigned =
            error.diagnostic.assign("diagnostic exceeds inline capacity");
        assert(assigned);
    }
    return error;
}
