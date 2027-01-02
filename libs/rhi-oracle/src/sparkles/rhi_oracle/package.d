/**
Test-only: frames recorded from Sparkles applications, drawn by a minimal
painter on `sparkles:rhi` ($(MREF sparkles,rhi_oracle,painter)) and by the
reference canvas of `sparkles:ui-vulkan` ($(MREF sparkles,rhi_oracle,canvas)) on
one GPU, and compared pixel by pixel
($(LINK2 ../../../../docs/specs/rhi/backends.md, backends), RHB15).
*/
module sparkles.rhi_oracle;
