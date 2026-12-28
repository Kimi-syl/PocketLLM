#import "LlamaBridge.h"
#if __has_include("pocketmoe.h")
#include "pocketmoe.h"
#endif
// Exposes SdContext/SdImage to Swift. Without this the ObjC++ bridge compiles
// but Swift cannot see the types and SdEngine fails with "cannot find type".
#import "SdBridge.h"
// Optional dynamic ABI bridge for Kimi-syl/Kernarium Linux 6.18 UML runtime.
#import "KernariumRuntimeAPI.h"
