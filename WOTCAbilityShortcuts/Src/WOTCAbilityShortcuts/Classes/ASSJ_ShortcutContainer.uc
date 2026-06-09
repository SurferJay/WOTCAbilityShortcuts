//---------------------------------------------------------------------------------------
//  FILE:    ASSJ_ShortcutContainer.uc
//  AUTHOR:  SurferJay
//  PURPOSE: Per-flag panel that displays a palette of ability shortcut icons for the
//           active unit targeting this flag's unit. Spawned and lifecycle-managed
//           by ASSJ_ShortcutContainerManager.
//
//  ENTRY POINTS:
//  - All creation routed through ASSJ_ShortcutContainerManager.CreateContainerForUnit
//
//  PALETTE:
//  - Uses pooled UIIcon instances spawned as children of self (child of flag).
//    initIsClickable=true sets bProcessesMouseEvents for click and hover detection.
//    initShowIconBG=true gives icons their standard border.
//  - Filtered via ShouldShowAbilityIcon then further to abilities targeting this unit.
//  - Hover tooltips show ability friendly name via ASSJ_HoverTextManager.
//
//  POSITION:
//  - Base offset (PaletteOffsetX/Y) resolved at template init from MasterPaletteOffsets.
//  - Dynamic offset from GetContainerOffset accounts for active mods and flag state.
//  - Same multi-mod offset system as F1SSJ_Shortcut.
//
//  CLICK HANDLING:
//  - Each icon registered with ASSJ_TacticalInputManager on creation.
//  - On click, routes to ASSJ_ShortcutContainerManager.OnAbilityClicked.
//
//  DAMAGE PREVIEW:
//  - OnIconHover calls UIUnitFlagManager.SetAbilityDamagePreview for the hovered icon's
//    ability and target, highlighting the target flag's health bar with predicted damage.
//  - OnIconUnhover calls ClearAbilityDamagePreview to restore the flag's normal state.
//  - OnIconUnhover gates bTargetingActive - returns false while the targeting menu is
//    raised, preserving the targeting system's own damage preview after an icon click.
//  - All three are registered via ASSJ_HoverTextManager.SetPanelHoverCallbacks and fire
//    after the spawn queue delay, preventing spam during rapid mouse movement.
//
//  REDUNDANT REBUILD PREVENTION:
//  - LastNewEntries caches the PaletteEntry array from the last successful rebuild.
//  - RebuildPalette compares new entries against LastNewEntries before doing any work.
//  - If identical (same ability ObjectIDs and target indices in the same order), skips all
//    Flash writes and calls Show() if hidden. Persists across hide/show cycles so toggle-spam
//    re-shows are free. Only invalidated when entry data actually changes.
//
//  CLEANUP:
//  - Removed on mission end via manager cleanup or flag rebuild at turn start.
//---------------------------------------------------------------------------------------
class ASSJ_ShortcutContainer extends UIPanel config(AbilityShortcuts);

// == Master Offsets ====================================================================
// Array of per-mod base offsets. DetermineMasterOffset picks the first entry whose
// DLCIdentifier is active (or empty for vanilla) and whose bShiftVertical matches.
struct MasterOffset {
    var name DLCIdentifier;
    var int  X_OFFSET;
    var int  Y_OFFSET;
    var bool bShiftVertical;
};
var config array<MasterOffset> MasterPaletteOffsets;

// == White/Blacklist ===================================================================
var config bool        bListIsWhitelist;
var config array<name> AbilitiesList;

// == Commander White/Blacklist =========================================================
var config bool        bHideCmdAbilities;
var config bool        bCmdListIsWhitelist;
var config array<name> CmdAbilitiesList;

// == Resolved Offsets ==================================================================
var config float PaletteOffsetX; // dynamic: resolved from MasterPaletteOffsets at template init
var config float PaletteOffsetY; // dynamic: resolved from MasterPaletteOffsets at template init

// == General Config ====================================================================
var config int  IconSize;
var config int  IconSpacing;
var config bool bShiftVertical;
var config bool bMoveForLootAndConcealment;
var config int  LootConcOffsetVert;
var config int  LootConcOffsetHori;

// == Hover Config ======================================================================
var config string HoverSide;
var config int    HoverFontSize;
var config int    HoverOffsetX;
var config int    HoverOffsetY;
var config int    HoverPaddingX;
var config int    HoverPaddingY;
var config int    HoverAlpha;

// == Palette State =====================================================================
struct PaletteEntry {
    var UIIcon                  Icon;
    var AvailableAction         Action;
    var int                     TargetIdx;
    var XComGameState_Ability   AbilityState; // cached for damage preview and icon display; avoids per-frame history lookups
};
var array<PaletteEntry> PaletteEntries;  // pooled; grown as needed, never shrunk
var array<PaletteEntry> LastNewEntries;  // cached result of last successful rebuild; used to skip redundant rebuilds

var UIUnitFlag                    MyFlag;
var int                           TargetUnitObjectID;
var ASSJ_ShortcutContainerManager ShortcutMgr;

// ==========================================================================================
// INITIALIZATION
// ==========================================================================================

simulated function UIPanel InitPanel(optional name InitName, optional name InitLibID) {
    MyFlag = UIUnitFlag(Owner);
    if (MyFlag == none) return none;

    TargetUnitObjectID = MyFlag.StoredObjectID;

    super.InitPanel(InitName, InitLibID);
    Hide();

    return self;
}

simulated function SetShortcutManager(UIPanel Parent) {
	local ASSJ_ShortcutContainerManager MyMgr;

	MyMgr = ASSJ_ShortcutContainerManager(Parent);
	if (MyMgr != none) ShortcutMgr = MyMgr;
}

// ==========================================================================================
// MASTER OFFSET RESOLUTION
// ==========================================================================================

// Called from X2DLCInfo_WOTCAbilityShortcut.OnPostTemplatesCreated.
static function DetermineMasterOffset() {
    local MasterOffset Entry;
    local string       _Label;

    foreach default.MasterPaletteOffsets(Entry) {
        if (Entry.bShiftVertical == default.bShiftVertical && (Entry.DLCIdentifier == '' || `Utils.IsModActive(Entry.DLCIdentifier))) {
            default.PaletteOffsetX = Entry.X_OFFSET;
            default.PaletteOffsetY = Entry.Y_OFFSET;
            _Label = Entry.DLCIdentifier == '' ? "Vanilla (basegame)" : string(Entry.DLCIdentifier) @ "(mod)";
            `Utils.Log("ASSJ DetermineMasterOffset: " @ _Label @ "/ bShiftVertical=" @ string(Entry.bShiftVertical) @ "/ X=" @ default.PaletteOffsetX @ "/ Y=" @ default.PaletteOffsetY);
            return;
        }
    }
    `Utils.Log("ASSJ DetermineMasterOffset: WARNING - no matching entry found in MasterPaletteOffsets");
}

// ==========================================================================================
// PALETTE REBUILD
// ==========================================================================================

function bool RebuildPalette(XComGameState_Unit ActiveUnitState, const out GameRulesCache_Unit UnitCache) {
    local ASSJ_TacticalInputManager TacInputMgr;
    local ASSJ_HoverTextManager     HoverMgr;
    local int                       i, j, XPos, bCommanderAbility;
    local AvailableAction           Action;
	local XComGameState_Ability     AbilityState;
	local bool                      bHasWhitelist, bHasBlacklist, bHasCmdWhitelist, bHasCmdBlacklist, bWhitelisted, bBlacklisted;
    local AvailableTarget           Target;
    local PaletteEntry              Entry;
    local array<PaletteEntry>       NewEntries;
    local string                    IconPath, AbilityName, CBACColor, HoverText;

    if (ShortcutMgr == none) return false;

    TacInputMgr = class'ASSJ_TacticalInputManager'.static.Get();
    HoverMgr    = class'ASSJ_HoverTextManager'.static.GetOrCreate();
	
	bHasWhitelist    = ( default.bListIsWhitelist    && default.AbilitiesList.   Length > 0);
	bHasBlacklist    = (!default.bListIsWhitelist    && default.AbilitiesList.   Length > 0);
	bHasCmdWhitelist = ( default.bCmdListIsWhitelist && default.CmdAbilitiesList.Length > 0);
	bHasCmdBlacklist = (!default.bCmdListIsWhitelist && default.CmdAbilitiesList.Length > 0);

    // Build NewEntries
    for (i = 0; i < UnitCache.AvailableActions.Length; i++) {
        Action = UnitCache.AvailableActions[i];
		AbilityState = XComGameState_Ability(`XCOMHISTORY.GetGameStateForObjectID(Action.AbilityObjectRef.ObjectID));

		// Standard skips
        if (Action.AvailableCode != 'AA_Success' || Action.AvailableTargets.Length == 0                   ) continue; // skip if unavailable or targetless
        if (!class'UITacticalHUD_AbilityContainer'.static.ShouldShowAbilityIcon(Action, bCommanderAbility)) continue; // skip if shouldn't show
		
		// White/blacklist skips
		bWhitelisted = bHasWhitelist && default.AbilitiesList.Find(AbilityState.GetMyTemplateName()) != INDEX_NONE;
		bBlacklisted = bHasBlacklist && default.AbilitiesList.Find(AbilityState.GetMyTemplateName()) != INDEX_NONE;
		if ((bHasWhitelist && !bWhitelisted) || (bHasBlacklist && bBlacklisted)) continue; // skip relevant blacklisted abilities
		
		// Commander ability skips
		if (default.bHideCmdAbilities && bCommanderAbility > 0) continue; // skip commander abilities, if applicable
		bWhitelisted = bHasCmdWhitelist && default.CmdAbilitiesList.Find(AbilityState.GetMyTemplateName()) != INDEX_NONE;
		bBlacklisted = bHasCmdBlacklist && default.CmdAbilitiesList.Find(AbilityState.GetMyTemplateName()) != INDEX_NONE;
		if (((bHasCmdWhitelist && !bWhitelisted) || (bHasCmdBlacklist && bBlacklisted)) && bCommanderAbility > 0) continue; // skip relevant commander abilities

        for (j = 0; j < Action.AvailableTargets.Length; j++) {
            Target = Action.AvailableTargets[j];
            if (Target.PrimaryTarget.ObjectID != TargetUnitObjectID) continue;
            Entry.Action       = Action;
            Entry.TargetIdx    = j;
			Entry.AbilityState = AbilityState; // always cache to avoid downstream re-lookup
            NewEntries.AddItem(Entry);
            break; // break now that we've processed self
        }
    }
    NewEntries.Sort(SortByPriority); // Sort by ShotHUDPriority descending, matching the HUD's ordering.

    // Skip rebuild if entries are identical to last build.
    if (NewEntriesMatch(NewEntries)) {
        if (NewEntries.Length > 0 && !bIsVisible) Show();
        return LastNewEntries.Length > 0;
    }

    LastNewEntries = NewEntries;

    // Create new entries.
    while (PaletteEntries.Length < NewEntries.Length) {
        Entry.Icon = Spawn(class'UIIcon', self);
        Entry.Icon.InitIcon(name("ASSJ_Icon_" $ PaletteEntries.Length), "", true, true, default.IconSize);
        PaletteEntries.AddItem(Entry);

        // Register once on pool growth, not every rebuild. The handler is stable across
        // rebuilds - only the Action/TargetIdx/AbilityState data changes, updated in-place below.
        if (TacInputMgr != none)
            TacInputMgr.RegisterListener('LeftMouseButton', Entry.Icon, OnIconClicked);
    }

    // Update existing entries.
    XPos = 0;
    for (i = 0; i < NewEntries.Length; i++) {
        PaletteEntries[i].Action    = NewEntries[i].Action;
        PaletteEntries[i].TargetIdx = NewEntries[i].TargetIdx;

		AbilityState = NewEntries[i].AbilityState;
        PaletteEntries[i].AbilityState = AbilityState;

        IconPath    = AbilityState != none ? AbilityState.GetMyIconImage()    : "";
        AbilityName = AbilityState != none ? AbilityState.GetMyFriendlyName() : "";

        PaletteEntries[i].Icon.LoadIcon(IconPath);
        PaletteEntries[i].Icon.SetSize(default.IconSize, default.IconSize);
        PaletteEntries[i].Icon.SetPosition(XPos, 0);
        PaletteEntries[i].Icon.SetBGColorState(eUIState_Normal); // normal state fill matches the HUD's standard ability icon appearance

        // Apply CBAC border color if active, otherwise leave default.
        if (`Utils.IsModActive('WOTC_CostBasedAbilityColors')) {
            CBACColor = GetAbilityCBACColor(AbilityState, NewEntries[i].Action);
            if (CBACColor != "") PaletteEntries[i].Icon.SetBGColor(CBACColor);
        }

        PaletteEntries[i].Icon.Show();

        if (HoverMgr != none) {
            HoverText = "<p align='CENTER'><font size='" $ default.HoverFontSize $ "'>" $ AbilityName $ "</font></p>";
            HoverMgr.SetPanelHoverText(PaletteEntries[i].Icon, HoverText, HoverSide, HoverOffsetX, HoverOffsetY, HoverPaddingX, HoverPaddingY, HoverAlpha, false, MyFlag, TargetUnitObjectID);
            if (ShortcutMgr != none) HoverMgr.SetPanelHoverCallbacks(PaletteEntries[i].Icon, OnIconHover, OnIconUnhover);
        }

        XPos += default.IconSize + default.IconSpacing;
    }

    for (i = NewEntries.Length; i < PaletteEntries.Length; i++) {
        PaletteEntries[i].Icon.Hide();
        if (HoverMgr != none) HoverMgr.ClearPanelHoverText(PaletteEntries[i].Icon);
    }

    // Apply container position after determining what's visible.
    UpdateContainerPosition();

    if (NewEntries.Length > 0) Show();
    else                       Hide();

    return NewEntries.Length > 0;
}

// Returns true if NewEntries matches LastNewEntries exactly by ability ObjectID and TargetIdx.
function bool NewEntriesMatch(const out array<PaletteEntry> NewEntries) {
    local int i;

    if (NewEntries.Length != LastNewEntries.Length) return false;

    for (i = 0; i < NewEntries.Length; i++) {
        if (NewEntries[i].Action.AbilityObjectRef.ObjectID != LastNewEntries[i].Action.AbilityObjectRef.ObjectID) return false;
        if (NewEntries[i].TargetIdx                        != LastNewEntries[i].TargetIdx                       ) return false;
    }

    return true;
}

function int SortByPriority(PaletteEntry A, PaletteEntry B) {
    if (A.Action.ShotHUDPriority < B.Action.ShotHUDPriority) return  1;
    if (A.Action.ShotHUDPriority > B.Action.ShotHUDPriority) return -1;
    return 0;
}

// CBAC uses MCO to replace UITacticalHUD_Ability engine-wide. If active, every
// UITacticalHUD_Ability instance in the HUD IS the CBAC subclass at runtime - including
// m_arrUIAbilities[0]. Casting it gives us access to GetAbilityBorderColor and all of
// CBAC's config (colors, overrides) without any direct class dependency on our side.
function string GetAbilityCBACColor(XComGameState_Ability AbilityState, AvailableAction Action) {
    local UITacticalHUD_Ability_WOTC_CostBasedAbilityColors CBACAbility;

    CBACAbility = UITacticalHUD_Ability_WOTC_CostBasedAbilityColors(`PRES.m_kTacticalHUD.m_kAbilityHUD.m_arrUIAbilities[0]);
    if (CBACAbility == none) return "";

    return CBACAbility.GetAbilityBorderColor(AbilityState, Action);
}

function HidePalette() {
    Hide();
}

// ==========================================================================================
// HOVER CALLBACKS (DAMAGE PREVIEW)
// ==========================================================================================

// Fired by ASSJ_HoverTextManager after the spawn queue delay when an icon is hovered.
// Sets the damage preview on this flag so its health bar reflects the ability's predicted damage.
function OnIconHover(UIPanel Panel) {
    local int i;

    for (i = 0; i < PaletteEntries.Length; i++) {
        if (PaletteEntries[i].Icon != UIIcon(Panel)) continue;
        if (PaletteEntries[i].AbilityState == none)  return;
        `PRES.m_kUnitFlagManager.SetAbilityDamagePreview(MyFlag, PaletteEntries[i].AbilityState, `XCOMHISTORY.GetGameStateForObjectID(TargetUnitObjectID).GetReference());
        return;
    }
}

// Fired by ASSJ_HoverTextManager when the hover ends. Clears all damage previews.
// Gated by ShortcutMgr.bTargetingActive so that it can't clear the targeting system's
// own damage preview, should it be active.
function OnIconUnhover(UIPanel Panel) {
	if (!ShortcutMgr.bTargetingActive) `PRES.m_kUnitFlagManager.ClearAbilityDamagePreview();
}

// ==========================================================================================
// CLICK HANDLING
// ==========================================================================================

function bool OnIconClicked(UIPanel Panel, name Key, EInputEvent Event, bool bReleaseMatch, Object Metadata) {
    local int i;

    if (Event != IE_Released || !bReleaseMatch || ShortcutMgr == none) return false;

    for (i = 0; i < PaletteEntries.Length; i++) {
        if (UIIcon(Panel) != PaletteEntries[i].Icon) continue;
        ShortcutMgr.OnAbilityClicked(PaletteEntries[i].Action, PaletteEntries[i].TargetIdx);
        return true;
    }
	return false;
}

// ==========================================================================================
// POSITION
// ==========================================================================================

// Full reposition - called on init, watch callbacks, and exec offset commands.
function UpdateContainerPosition() {
    local float OffsetX, OffsetY;

    GetContainerOffset(OffsetX, OffsetY);
    SetPosition(default.PaletteOffsetX + OffsetX, default.PaletteOffsetY + OffsetY);
}

// Resolves the dynamic offset on top of the master base, accounting for active mods
// and current flag state. Each branch handles a mod that changes the flag's layout.
function GetContainerOffset(optional out float OffsetX, optional out float OffsetY) {
    if (MyFlag == none) return;

    // Mod-specific vertical bumps to sync to their unit flags.
    // Only one branch runs - priority order matches flag layout complexity (most impactful first).
         if (`Utils.HasModWOTCLootIndicator_Extended()) GetFlagYShift          (OffsetY);
    else if (`Utils.HasModWOTCLootIndicator         ()) GetFlagYShift          (OffsetY);
    else if (`Utils.HasModTacticalStatOverhaul      ()) OffsetY = 0; // TSO anchors the flag name at a fixed position; no dynamic shift needed
    else if (`Utils.HasModShowHealthValuesWOTC      ()) GetStandardOffsetY     (OffsetY);
    else if (`Utils.HasModNumericHealthDisplayWotC  ()) GetNumericHealthOffsetY(OffsetY);
    else                                                GetStandardOffsetY     (OffsetY);

    // bMoveForLootAndConcealment fast-exit; GetLootAndConcealmentOffset also guards
    // on bShiftVertical internally since the bump only applies to vertical layouts.
    if (bMoveForLootAndConcealment) GetLootAndConcealmentOffset(OffsetX, OffsetY);
}

// Shift to sync with unit flag for vanilla (works for some mods, too).
function GetStandardOffsetY(out float OffsetY) {
    local XComGameState_Unit UnitState;

    UnitState = XComGameState_Unit(`XCOMHISTORY.GetGameStateForObjectID(MyFlag.StoredObjectID));
    if (UnitState == none) return;

    // Templar focus adds a row above the flag name; bump up to compensate.
    if (UnitState.GetTemplarFocusEffectState() != none) OffsetY += -18;

    // Units without shields skip the shield row; bump down to stay aligned to the name.
    // Note: LootIndicator guts the vanilla shield display, so we check eStat_ShieldHP directly.
    if (UnitState.GetMaxStat(eStat_ShieldHP) <= 0 && default.bShiftVertical) OffsetY += 18;

    // Will system adds a row; bump up to compensate.
    if (MyFlag.m_bUsesWillSystem && default.bShiftVertical) OffsetY += -11;
}

// Shift to sync with unit flag for Unit Flag Extended & LootIndicator.
// GetYShift/GetShieldShift account for all the dynamic rows those mods add,
// so we don't need to replicate their logic here.
function float GetFlagYShift(optional out float OffsetY) {
    if (default.bShiftVertical && `Utils.HasModWOTCLootIndicator_Extended() && UIUnitFlagExtended(MyFlag) != none) OffsetY += UIUnitFlagExtended(MyFlag).GetYShift     ();
    if (default.bShiftVertical && `Utils.HasModWOTCLootIndicator         () && WOTCLootIndicator (MyFlag) != none) OffsetY += WOTCLootIndicator (MyFlag).GetShieldShift();
    return OffsetY;
}

function GetNumericHealthOffsetY(out float OffsetY) {
    local XComGameState_Unit UnitState;

    UnitState = XComGameState_Unit(`XCOMHISTORY.GetGameStateForObjectID(MyFlag.StoredObjectID));
    if (UnitState == none) return;

    // NHD only needs a Templar focus bump when not shifting vertically;
    // the vertical layout already accounts for it via GetStandardOffsetY's path.
    OffsetY += (!default.bShiftVertical && UnitState.GetTemplarFocusEffectState() != none) ? 13 : 0;
}

// Bumps the label away from the concealment or loot icon when shifting vertically,
// since those icons occupy the same horizontal band as our label.
function GetLootAndConcealmentOffset(out float OffsetX, out float OffsetY) {
    local bool bBumpHorizontal, bHasLoot;

    // Only relevant for vertical layouts where icons and label share horizontal space.
    if (!default.bMoveForLootAndConcealment || !default.bShiftVertical) return;

    // TSO and NHD place icons differently; no bump needed for those.
    if (`Utils.HasModTacticalStatOverhaul() || `Utils.HasModNumericHealthDisplayWotC()) return;

    bHasLoot = FlagHasLoot();
    if (!bHasLoot && !MyFlag.m_bConcealed) return;

    if (`Utils.HasModShowHealthValuesWOTC()) bBumpHorizontal = true;

    // UFE concealment icon position is unpredictable - always bump horizontal.
    if (bHasLoot || (`Utils.HasModWOTCLootIndicator_Extended() && MyFlag.m_bConcealed)) bBumpHorizontal = true;

    if (bBumpHorizontal) OffsetX += LootConcOffsetHori; // bump l/r, concealment icon is unpredictable
    else                 OffsetY += LootConcOffsetVert; // bump u/d, concealment icon is predictable
}

// Checks if any mod is adding a visible loot icon to this flag.
// Loot icons are not basegame - they're always mod-added.
function bool FlagHasLoot() {
    local UIIcon LootIcon;

    LootIcon = GetLootIcon();
    return LootIcon != none && LootIcon.bIsVisible;
}

function UIIcon GetLootIcon() {
    if (`Utils.HasModWOTCLootIndicator_Extended()) return UIUnitFlagExtended(MyFlag) != none ? UIUnitFlagExtended(MyFlag).LootIcon : none;
    if (`Utils.HasModWOTCLootIndicator         ()) return WOTCLootIndicator (MyFlag) != none ? WOTCLootIndicator (MyFlag).LootIcon : none;
    return none;
}

// ==========================================================================================
// DEBUG
// ==========================================================================================

function RefreshLayout() {
    local int i, XPos;

    XPos = 0;
    for (i = 0; i < PaletteEntries.Length; i++) {
        if (!PaletteEntries[i].Icon.bIsVisible) break;
        PaletteEntries[i].Icon.SetSize(default.IconSize, default.IconSize);
        PaletteEntries[i].Icon.SetPosition(XPos, 0);
        XPos += default.IconSize + default.IconSpacing;
    }

    UpdateContainerPosition();
}

// ==========================================================================================
// CLEANUP
// ==========================================================================================

simulated event Removed() {
    local ASSJ_TacticalInputManager TacInputMgr;
    local ASSJ_HoverTextManager     HoverMgr;
    local int                       i;

    TacInputMgr = class'ASSJ_TacticalInputManager'.static.Get();
    HoverMgr    = class'ASSJ_HoverTextManager'.static.Get();

    for (i = 0; i < PaletteEntries.Length; i++) {
        if (PaletteEntries[i].Icon == none) continue;
        if (TacInputMgr != none) TacInputMgr.UnregisterListener('LeftMouseButton', PaletteEntries[i].Icon);
        if (HoverMgr    != none) HoverMgr.ClearPanelHoverText(PaletteEntries[i].Icon);
    }

    super.Removed();
}

defaultproperties
{
    bAnimateOnInit = false;
}