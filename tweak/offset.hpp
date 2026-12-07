#pragma once
#include <cstdint>

namespace Offsets {
    constexpr uintptr_t GameFacade_CurrentMatchGame = 0x8;

    constexpr uintptr_t MatchGame_M_Match                 = 0x90;
    constexpr uintptr_t MatchGame_CameraModeMgr           = 0xA8;
    constexpr uintptr_t MatchGame_CameraControllerManager = 0xD8;

    // JMAGGLCNGIG (Match)
    constexpr uintptr_t JM_PlayerList  = 0x158;
    constexpr uintptr_t JM_PlayerList2 = 0x160;
    constexpr uintptr_t JM_PlayerList3 = 0x570;

    // Player
    constexpr uintptr_t Player_MainCameraTransform = 0x3E8;
    constexpr uintptr_t Player_TeamModeID          = 0x434;
    constexpr uintptr_t Player_IsClientBot         = 0x4A0;
    constexpr uintptr_t Player_CurrentAimRotation  = 0x1A8C;
    constexpr uintptr_t Player_CachedTransform     = 0x58;
    constexpr uintptr_t Player_Name                = 0x490;
    constexpr uintptr_t Player_OriginalName        = 0x498;
    constexpr uintptr_t Player_IsDeadBackingField  = 0xA6C; // get_IsReallyDead

    // Transform (Nativo - não mapeado no dump.cs, mas padrão Unity)
    constexpr uintptr_t Transform_Position = 0x38;
    constexpr uintptr_t Transform_Rotation = 0xA0;

    constexpr uintptr_t List_Data  = 0x10;
    constexpr uintptr_t List_Count = 0x18;
}