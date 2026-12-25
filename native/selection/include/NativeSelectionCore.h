#pragma once
#include <windows.h>
#ifdef NSCORE_EXPORTS
#define NS_API extern "C" __declspec(dllexport)
#else
#define NS_API extern "C" __declspec(dllimport)
#endif

enum NS_MOVE_COMMAND {
    NS_MOVE_LEFT = 1, NS_MOVE_RIGHT = 2, NS_MOVE_UP = 3, NS_MOVE_DOWN = 4,
    NS_MOVE_HOME = 5, NS_MOVE_END = 6, NS_MOVE_WORD_LEFT = 7,
    NS_MOVE_WORD_RIGHT = 8, NS_MOVE_WORD_END = 9
};
NS_API int __stdcall NS_Initialize(wchar_t* error, int errorCapacity);
NS_API int __stdcall NS_Begin(wchar_t* provider, int providerCapacity, wchar_t* error, int errorCapacity);
NS_API int __stdcall NS_Move(int command, wchar_t* error, int errorCapacity);
NS_API int __stdcall NS_SelectLine(wchar_t* error, int errorCapacity);
NS_API int __stdcall NS_Collapse(wchar_t* error, int errorCapacity);
NS_API int __stdcall NS_Copy(wchar_t* error, int errorCapacity);
NS_API int __stdcall NS_Cut(wchar_t* error, int errorCapacity);
NS_API void __stdcall NS_End();
NS_API int __stdcall NS_IsActive();
