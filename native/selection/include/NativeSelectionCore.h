#pragma once
#include <windows.h>
#ifdef NSCORE_EXPORTS
#define NS_API extern "C" __declspec(dllexport)
#else
#define NS_API extern "C" __declspec(dllimport)
#endif

// All offsets are native UTF-16 code-unit offsets. The provider owns its
// coordinate system; callers must not reinterpret offsets across providers.
NS_API int __stdcall NS_Initialize(wchar_t* error, int errorCapacity);
NS_API int __stdcall NS_Begin(wchar_t* provider, int providerCapacity,
                              wchar_t* error, int errorCapacity);
NS_API int __stdcall NS_Move(int virtualKey, wchar_t* error, int errorCapacity);
NS_API int __stdcall NS_Collapse(wchar_t* error, int errorCapacity);
NS_API int __stdcall NS_Copy(wchar_t* error, int errorCapacity);
NS_API int __stdcall NS_Cut(wchar_t* error, int errorCapacity);
NS_API void __stdcall NS_End();
NS_API int __stdcall NS_IsActive();
