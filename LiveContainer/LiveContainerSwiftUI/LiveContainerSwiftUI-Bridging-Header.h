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
// 缝合怪 V52: Gnoix AutoSign 整搬（AGPL-3.0，签名至主屏幕原链）
#import "GnoixAutoSign/AltSign/ALTAppleAPI.h"
#import "GnoixAutoSign/AltSign/ALTAppleAPI+Authentication.h"
#import "GnoixAutoSign/AltSign/ALTAnisetteData.h"
#import "GnoixAutoSign/AltSign/ALTAccount.h"
#import "GnoixAutoSign/AltSign/ALTAppleAPISession.h"
#import "GnoixAutoSign/AltSign/ALTTeam.h"
#import "GnoixAutoSign/AltSign/ALTDevice.h"
#import "GnoixAutoSign/AltSign/ALTAppID.h"
#import "GnoixAutoSign/AltSign/ALTAppGroup.h"
#import "GnoixAutoSign/AltSign/ALTProvisioningProfile.h"
#import "GnoixAutoSign/AltSign/ALTCertificate.h"
#import "GnoixAutoSign/AltSign/NSError+ALTErrors.h"
#import "GnoixAutoSign/ZSign/ZSignBridge.h"
#import "GnoixAutoSign/Services/GnoixOpenSSLConnection.h"

#import "ViewAppIntent.h"

#endif /* LiveContainerSwiftUI_Bridging_Header_h_h */
