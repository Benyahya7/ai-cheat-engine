// test_mono.cpp — fake Unity Mono runtime DLL for the v1.7.0 export-table
// test. A handful of exported mono_* functions; the bodies do nothing.
// The engine test loads it into health_target.exe ("mono" mode) and checks
// me_unity_info lists these exports by parsing the DLL's PE export table
// from memory.
// Build: cl.exe /LD /EHsc /O2 test_mono.cpp /link /OUT:mono.dll
#include <windows.h>

extern "C" {
__declspec(dllexport) void* mono_jit_init(const char* domain_name) {
    return nullptr;
}
__declspec(dllexport) void* mono_domain_get() { return nullptr; }
__declspec(dllexport) void* mono_class_from_name(void* image,
                                                 const char* namespaze,
                                                 const char* name) {
    return nullptr;
}
__declspec(dllexport) void mono_field_get_value(void* field, void* obj,
                                               void* value) {}
__declspec(dllexport) void* mono_string_new(void* domain, const char* str) {
    return nullptr;
}
__declspec(dllexport) void mono_thread_attach(void* domain) {}
}

BOOL APIENTRY DllMain(HMODULE /*module*/, DWORD /*reason*/,
                      LPVOID /*reserved*/) {
    return TRUE;
}
