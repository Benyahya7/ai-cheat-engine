// test_gameassembly.cpp — fake Unity IL2CPP runtime DLL for the v1.7.0
// export-table test. A handful of exported il2cpp_* functions with the
// real signatures' shapes; the bodies do nothing. The engine test loads
// it into health_target.exe ("unity" mode) and checks me_unity_info
// lists these exports by parsing the DLL's PE export table from memory.
// Build: cl.exe /LD /EHsc /O2 test_gameassembly.cpp /link /OUT:GameAssembly.dll
#include <windows.h>

extern "C" {
__declspec(dllexport) void il2cpp_init(const char* domain_name) {}
__declspec(dllexport) void* il2cpp_domain_get() { return nullptr; }
__declspec(dllexport) void* il2cpp_class_from_name(
    void* image, const char* namespaze, const char* name) {
    return nullptr;
}
__declspec(dllexport) void* il2cpp_field_get_value(void* field, void* obj) {
    return nullptr;
}
__declspec(dllexport) void* il2cpp_string_new(const char* str) {
    return nullptr;
}
__declspec(dllexport) void il2cpp_thread_attach(void* domain) {}
}

BOOL APIENTRY DllMain(HMODULE /*module*/, DWORD /*reason*/,
                      LPVOID /*reserved*/) {
    return TRUE;
}
