#pragma once

#ifdef _WIN32
#include <sys/stat.h>
#include <sys/mman.h>
// MinGW's default struct stat may use a 32-bit file size. The descriptor
// mapped by Rail must be the same 64-bit descriptor checked by the reader.
#pragma push_macro("stat")
#pragma push_macro("fstat")
#undef stat
#undef fstat
#define stat _stat64
#define fstat _fstat64
#endif
#include "rail.h"
#ifdef _WIN32
#pragma pop_macro("fstat")
#pragma pop_macro("stat")
#endif
