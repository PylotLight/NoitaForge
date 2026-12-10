#include "host.h"

HOST_STDCALL(user32, GetActiveWindow, 0) { ret_i32(c, 0); }
HOST_STDCALL(comdlg32, GetOpenFileNameA, 4) { ret_i32(c, 0); }
