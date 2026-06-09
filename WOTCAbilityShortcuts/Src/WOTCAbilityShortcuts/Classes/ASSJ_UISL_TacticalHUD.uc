//---------------------------------------------------------------------------------------
//  FILE:    ASSJ_UISL_TacticalHUD.uc
//  AUTHOR:  SurferJay
//  PURPOSE: Spawns ASSJ_ShortcutContainerManager as soon as the TacticalHUD is ready.
//
//  WHY A SCREEN LISTENER INSTEAD OF X2DLCInfo:
//  The manager must be spawned as a child of the TacticalHUD. X2DLCInfo OnPreMission
//  SOMETIMES fails to run when starting new missions or using RestartLevel.
//  UITacticalHUD.OnInit is the earliest guaranteed spawn point across all mission types.
//---------------------------------------------------------------------------------------
class ASSJ_UISL_TacticalHUD extends UIScreenListener;

event OnInit(UIScreen Screen) {
    if (UITacticalHUD(Screen) == none) return;
    class'ASSJ_ShortcutContainerManager'.static.GetOrCreate();
}
