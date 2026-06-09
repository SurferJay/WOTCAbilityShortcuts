// X2DLCInfo_WOTCAbilityShortcuts.uc
class X2DLCInfo_WOTCAbilityShortcuts extends X2DownloadableContentInfo;

static event InstallNewCampaign(XComGameState StartState) { class'XComGameState_ASSJ_Toggle'.static.GetOrCreateToggle(,StartState); } // start of campaign
static event OnLoadedSavedGame()                          { class'XComGameState_ASSJ_Toggle'.static.GetOrCreateToggle(); }            // first load w/the mod
static event OnLoadedSavedGameWithDLCExisting()           { class'XComGameState_ASSJ_Toggle'.static.GetOrCreateToggle(); }            // later load w/the mod

// Reset squad toggle to default @ mission start (GameState will handle persistentence)
static event OnPreMission(XComGameState StartGameState, XComGameState_MissionSite MissionState) {
	class'XComGameState_ASSJ_Toggle'.static.SetToggle(class'ASSJ_ShortcutContainerManager'.default.bDefaultToggleOn ? 1 : 0, StartGameState, true);
}

static event OnPostTemplatesCreated() {
	`Utils.InitModActiveBools();
    class'ASSJ_ShortcutContainer'.static.DetermineMasterOffset();
}

exec function ASSJDebugUpdatePalette(int OffX, int OffY, int Size, int Spacing) {
    local ASSJ_ShortcutContainerManager Mgr;
    local UIUnitFlagManager             FlagManager;
    local UIUnitFlag                    Flag;
    local ASSJ_ShortcutContainer        Container;

    Mgr = class'ASSJ_ShortcutContainerManager'.static.GetOrCreate();
    if (Mgr == none) return;

    class'ASSJ_ShortcutContainer'.default.PaletteOffsetX = OffX;
    class'ASSJ_ShortcutContainer'.default.PaletteOffsetY = OffY;
    class'ASSJ_ShortcutContainer'.default.IconSize       = Size;
    class'ASSJ_ShortcutContainer'.default.IconSpacing    = Spacing;

    FlagManager = `PRES.m_kUnitFlagManager;
    if (FlagManager == none) return;

    foreach FlagManager.m_arrFlags(Flag) {
        Container = ASSJ_ShortcutContainer(Flag.GetChild('ASSJ_ShortcutContainer', false));
        if (Container != none && Container.bIsVisible) Container.RefreshLayout();
    }
}