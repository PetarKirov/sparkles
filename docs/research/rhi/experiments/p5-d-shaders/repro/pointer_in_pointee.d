@compute(CompileFor.deviceOnly) module pointer_in_pointee;
import ldc.dcompute;
pragma(LDC_intrinsic, "llvm.spv.thread.id.i32")
int threadId(int dim) @safe pure nothrow @nogc;
struct Item { float v; GlobalPointer!float values; }
@kernel([64,1,1]) void walk(GlobalPointer!Item items, GlobalPointer!float outp) {
    const i = threadId(0);
    outp[i] = items[i].values[i] + items[i].v;
}
