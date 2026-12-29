//
//  LiveContainerSwiftUI-Bridging-Header.h.h
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//
#ifndef LiveContainerSwiftUI_Bridging_Header_h_h
#define LiveContainerSwiftUI_Bridging_Header_h_h
#include "LCAppInfo.h"
#include "../LiveContainer/LCSharedUtils.h"
#include "Utilities/LCUtils.h"
#include "Utilities/unarchive.h"
#include "MultitaskSupport/AppSceneViewController.h"
#include "MultitaskSupport/DecoratedAppSceneViewController.h"
#include "MultitaskSupport/LCStatusBarManager.h"
#include "MultitaskSupport/PiPManager.h"
#include "MultitaskSupport/VirtualWindowsHostView.h"
#include "../LiveContainer/FoundationPrivate.h"
#include "GnoixJIT/SideFFITypes.h" // 缝合怪 V30: Gnoix JIT FFI 类型
// 缝合怪 V79: 自己的签名引擎桥（ZSign）
#import "ZSign/ZSignBridge.h"

// ViewAppIntent is generated Swift (ViewApp.intentdefinition);
// official LC bridging header does not import a generated ObjC header.

#endif /* LiveContainerSwiftUI_Bridging_Header_h_h */
