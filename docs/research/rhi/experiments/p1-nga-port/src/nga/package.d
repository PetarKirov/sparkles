/// NoGraphicsAPI, ported to D: the API ($(MREF nga, api)) and one backend:
/// Metal 4 on macOS ($(MREF nga, metal, backend), P4), Vulkan elsewhere
/// ($(MREF nga, vulkan, backend)). Both implement the same functions with the
/// same signatures.
module nga;

public import nga.api;
version (NgaMetal) // set by the Metal configurations on macOS (dub.sdl)
    public import nga.metal.backend;
else
    public import nga.vulkan.backend;
