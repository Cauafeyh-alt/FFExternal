#pragma once
#include <cstdint>

namespace Offsets {
    constexpr uintptr_t GameFacade_CurrentMatchGame = 0x8;

    constexpr uintptr_t MatchGame_M_Match                 = 0x90;
    constexpr uintptr_t MatchGame_CameraModeMgr           = 0xA8;
    constexpr uintptr_t MatchGame_CameraControllerManager = 0xD8;

    constexpr uintptr_t JM_PlayerList  = 0x158;
    constexpr uintptr_t JM_PlayerList2 = 0x160;

    constexpr uintptr_t JM_Candidate_Min  = 0x60;
    constexpr uintptr_t JM_Candidate_Max  = 0x200;
    constexpr uintptr_t JM_Candidate_Step = 0x8;

    // v9.12: descoberta dinâmica em 2026-12-06 (FF build atual):
    //   TransfOff=0x3D0, PosOff=0x38
    // Defaults ajustados pros valores reais do device. Descoberta
    // em runtime (SetOffsetsLocked) continua sobrescrevendo, mas se
    // ela falhar no próximo spawn, os defaults já estão certos.
    constexpr uintptr_t Player_MainCameraTransform = 0x3D0;
    constexpr uintptr_t Player_TeamModeID          = 0x434;
    constexpr uintptr_t Player_IsClientBot         = 0x4A0;
    constexpr uintptr_t Player_CurrentAimRotation  = 0x1AA4;
    constexpr uintptr_t Player_CachedTransform     = 0x58;

    constexpr uintptr_t Transform_Position = 0x38;
    constexpr uintptr_t Transform_Rotation = 0xA0;

    constexpr uintptr_t List_Data  = 0x10;
    constexpr uintptr_t List_Count = 0x18;
}