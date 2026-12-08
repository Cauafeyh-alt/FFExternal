#pragma once
#include <cstdint>

// Offsets verificados no dump IL2CPP (metadata v31) + disassembly do UnityFramework.
namespace Offsets {
    // ---------------- GameFacade (campos static) ----------------
    constexpr uintptr_t GameFacade_CurrentMatchGame  = 0x8;
    constexpr uintptr_t GameFacade_LocalPlayerUserID = 0x58; // ulong

    // ---------------- MatchGame ----------------
    constexpr uintptr_t MatchGame_M_Match                 = 0x90; // JMAGGLCNGIG
    constexpr uintptr_t MatchGame_CameraModeMgr           = 0xA8;
    constexpr uintptr_t MatchGame_CameraControllerManager = 0xD8;

    // ---------------- JMAGGLCNGIG (m_Match) ----------------
    // List<Player> confirmadas no dump:
    constexpr uintptr_t JM_PlayerList  = 0x158; // LMOIPODCHOL
    constexpr uintptr_t JM_PlayerList2 = 0x160; // DPFFPGAFGDK

    // ---------------- Entity / ReplicationEntity ----------------
    constexpr uintptr_t Entity_CachedTransform         = 0x58; // Transform m_CachedTransform
    constexpr uintptr_t ReplicationEntity_PRIDataPool  = 0x70; // IPRIDataPool m_PRIDataPool

    // ---------------- Player ----------------
    constexpr uintptr_t Player_MainCameraTransform = 0x3E8; // Transform
    constexpr uintptr_t Player_UserID              = 0x3F8; // ulong DBGOHLDFABH (get_UserID)
    constexpr uintptr_t Player_TeamIndex           = 0x430; // int <DJJMAHEIDID>k__BackingField (get_TeamIndex)
    constexpr uintptr_t Player_TeamModeID          = 0x434; // uint
    constexpr uintptr_t Player_IsShowEquip         = 0x438; // bool
    constexpr uintptr_t Player_NickName            = 0x490; // string BDHGDLFDHAL (get_NickName)
    constexpr uintptr_t Player_OriginalNickName    = 0x498; // string
    constexpr uintptr_t Player_IsClientBot         = 0x4A0; // bool
    constexpr uintptr_t Player_AimRotation         = 0x614; // Quaternion <AKKPEKIHGAH>k__BackingField (GetAimRotation)
    constexpr uintptr_t Player_AimRotation2        = 0x628; // Quaternion <GKOPDDOCJMC>k__BackingField
    constexpr uintptr_t Player_CurrentAimRotation  = 0x1A8C; // Quaternion m_CurrentAimRotation

    // ---------------- UnityEngine.Object ----------------
    constexpr uintptr_t UnityObject_CachedPtr = 0x10; // IntPtr m_CachedPtr

    // ---------------- UnityEngine.Transform nativo ----------------
    // O Transform gerenciado NAO tem campos de posicao/rotacao no dump.
    // Tudo vive na estrutura nativa acessada via m_CachedPtr.
    constexpr uintptr_t NativeTransform_Hierarchy  = 0x38;
    constexpr uintptr_t NativeTransform_Index      = 0x40;
    constexpr uintptr_t TransformHierarchy_Data    = 0x18; // TransformData*
    constexpr uintptr_t TransformHierarchy_Parents = 0x20; // int* parentIndices
    constexpr uintptr_t TransformData_Stride       = 0x30;
    constexpr uintptr_t TransformData_Position     = 0x00; // Vector3 localPosition
    constexpr uintptr_t TransformData_Rotation     = 0x10; // Quaternion localRotation
    constexpr uintptr_t TransformData_Scale        = 0x20; // Vector3 localScale

    // ---------------- Arrays/Listas gerenciadas ----------------
    constexpr uintptr_t List_Data      = 0x10;
    constexpr uintptr_t List_Count     = 0x18;
    constexpr uintptr_t Array_Data     = 0x10;
    constexpr uintptr_t Array_Length   = 0x18;
    constexpr uintptr_t Array_Elements = 0x20;

    // ---------------- ReplicationDataPool ----------------
    constexpr uintptr_t ReplicationPool_Datas       = 0x10; // ReplicationData[]
    constexpr uintptr_t ReplicationPool_MaxVarCount = 0x18; // int
    constexpr uintptr_t ReplicationArray_Length     = 0x18;
    constexpr uintptr_t ReplicationArray_Elements   = 0x20;
    constexpr uintptr_t ReplicationData_Value       = 0x18; // union (float em +0x18)
}