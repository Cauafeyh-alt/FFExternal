#pragma once
#include <cstdint>

namespace Offsets {
    // GameFacade
    constexpr uintptr_t GameFacade_CurrentMatchGame   = 0x8;
    constexpr uintptr_t GameFacade_LocalPlayerUserID  = 0x58;

    // MatchGame
    constexpr uintptr_t MatchGame_M_Match = 0x90;

    // JMAGGLCNGIG
    constexpr uintptr_t JM_PlayerList  = 0x158;
    constexpr uintptr_t JM_PlayerList2 = 0x160;
    constexpr uintptr_t JM_PlayerList3 = 0x570;

    // Player
    constexpr uintptr_t Player_MainCameraTransform = 0x3E8;
    constexpr uintptr_t Player_TeamIndex           = 0x430;
    constexpr uintptr_t Player_IsClientBot         = 0x4A0;
    constexpr uintptr_t Player_UserID              = 0x3F8;
    constexpr uintptr_t Player_CurrentAimRotation  = 0x1A8C;
    constexpr uintptr_t Player_AimRotation         = 0x614;
    constexpr uintptr_t Player_NickName            = 0x490;
    constexpr uintptr_t Player_OriginalNickName    = 0x498;

    // Unity Native Transform Walk
    constexpr uintptr_t UnityObject_CachedPtr      = 0x10;
    constexpr uintptr_t Entity_CachedTransform     = 0x58; // dentro de Player/Entity
    constexpr uintptr_t NativeTransform_Hierarchy  = 0x38;
    constexpr uintptr_t NativeTransform_Index      = 0x40;
    constexpr uintptr_t TransformHierarchy_Data    = 0x18;
    constexpr uintptr_t TransformHierarchy_Parents = 0x20;
    constexpr uintptr_t TransformData_Stride       = 0x30;
    constexpr uintptr_t TransformData_Position     = 0x00;
    constexpr uintptr_t TransformData_Rotation     = 0x10;
    constexpr uintptr_t TransformData_Scale        = 0x20;

    // ReplicationEntity / Data Pool (HP)
    constexpr uintptr_t ReplicationEntity_PRIDataPool = 0x70;
    constexpr uintptr_t ReplicationPool_MaxVarCount   = 0x18;
    constexpr uintptr_t ReplicationPool_Datas         = 0x10;
    constexpr uintptr_t ReplicationArray_Length       = 0x18;
    constexpr uintptr_t ReplicationArray_Elements     = 0x20;
    constexpr uintptr_t ReplicationData_Value         = 0x10;

    // Collections (List<T> / Array<T>)
    constexpr uintptr_t List_Data       = 0x10;
    constexpr uintptr_t List_Count      = 0x18;
    constexpr uintptr_t Array_Length    = 0x18;
    constexpr uintptr_t Array_Elements  = 0x20;
}