@compute(CompileFor.deviceOnly) module linked_list;
import ldc.dcompute;
pragma(LDC_intrinsic, "llvm.spv.thread.id.i32")
int threadId(int dim) @safe pure nothrow @nogc;
struct Node { float v; GlobalPointer!Node next; }
@kernel([64,1,1]) void walk(GlobalPointer!Node head, GlobalPointer!float outp) {
    const i = threadId(0);
    outp[i] = head.next.v;
}
