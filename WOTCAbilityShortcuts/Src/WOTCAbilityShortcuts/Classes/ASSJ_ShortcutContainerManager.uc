//---------------------------------------------------------------------------------------
//  FILE:    ASSJ_ShortcutContainerManager.uc
//  AUTHOR:  SurferJay
//  PURPOSE: Self-managing singleton, child of UITacticalHUD.
//           Manages the lifecycle of all ASSJ_ShortcutContainer instances on unit flags.
//           Drives palette visibility via configurable key input and active unit tracking.
//
//  SPAWN POINT:
//  - ASSJ_UISL_TacticalHUD.OnInit spawns this as a child of UITacticalHUD.
//
//  ACTIVE UNIT TRACKING:
//  - X2VisualizationMgrObserverInterface.OnActiveUnitChanged fires when the active
//    unit changes. No watch variable needed - the observer provides this directly.
//
//  CACHE INVALIDATION:
//  - Unconditional on viz block complete, turn start, active unit change, and targeting
//    begin/end. Invalidation hides the palette then calls AutoShowPalette. This guarantees
//    that ShowPalette must run next for each unit, re-showing or re-generating the palette.
//  - Without Realtime mode, user must re-trigger via the toggle key after each invalidation.
//
//  PALETTE KEYS:
//  - ToggleKeys: config array of key name strings; any key toggles the palette.
//  - bToggledOn: runtime state; true while the user has toggled the palette on.
//    In Realtime mode this acts as an override gate - auto-show only fires when true.
//    Toggling off suppresses auto-show until the user toggles on again.
//
//  REALTIME MODE:
//  - bRealtimeMode (config): when on, any qualifying state change auto-shows the palette if
//    bToggledOn and conditions allow (player turn, not targeting). Auto-show runs through
//    AutoShowPalette -> ShowPalette immediately on Invalidate. RebuildPalette's cached
//    LastNewEntries makes repeated ShowPalette calls cheap - Flash writes only fire when
//    the entry data actually changes.
//  - When off, palette only shows on explicit toggle key press.
//
//  TARGETING INTEGRATION:
//  - Watches UITacticalHUD.m_isMenuRaised to detect targeting begin/end.
//  - Hides palette when targeting opens.
//  - In Realtime mode, auto-restores when targeting closes if bToggledOn.
//  - Without Realtime mode, user must re-trigger after targeting closes.
//
//  CLEANUP:
//  - Full cleanup on mission end via Removed() when TacticalHUD is destroyed.
//---------------------------------------------------------------------------------------
class ASSJ_ShortcutContainerManager extends UIPanel config(AbilityShortcuts) implements(X2VisualizationMgrObserverInterface);

// == Config ============================================================================
var config array<name> ToggleKeys;       // keys that toggle the palette
var config bool        bRealtimeMode;    // true = auto-show on qualifying state changes; false = explicit toggle only
var config bool        bDefaultToggleOn; // the toggle will default to this state on each init
var config bool        bTogglePersists;  // 

// == Flag Polling ======================================================================
var int FlagAttempts; // tracks AwaitFlags() retry count; guards against infinite loop

// == Active Unit =======================================================================
var XComGameState_Unit ActiveUnitState; // cached for container rebuild queries

// == Palette Gates =====================================================================
var bool bPlayerTurn;      // false during non-player turns
var bool bTargetingActive; // true while targeting is active

// == Toggle State ======================================================================
var bool bToggledOn;       // true while user has toggled the palette on; gates Realtime auto-show

// == Targeting Watch ===================================================================
var int TargetingWatch;

// ==========================================================================================
// INITIALIZATION
// ==========================================================================================

simulated function UIPanel InitPanel(optional name InitName, optional name InitLibID) {
	local XComGameState_ASSJ_Toggle Toggle;

    super.InitPanel(InitName, InitLibID);

    FlagAttempts     = 0;
	bToggledOn       = default.bDefaultToggleOn;
    bPlayerTurn      = true;
    bTargetingActive = false;

	// Get toggle from GameState if persisting and retrieved successfully
	if (bTogglePersists && class'XComGameState_ASSJ_Toggle'.static.GetOrCreateToggle(Toggle) != -1)
		bToggledOn = Toggle.ToggleState == 1;

    `XCOMVISUALIZATIONMGR.RegisterObserver(self);
    RegisterForEvents();
    RegisterPaletteKeyCallbacks();
    AwaitFlags();

    // Watch m_isMenuRaised to detect targeting begin/end.
    TargetingWatch = WorldInfo.MyWatchVariableMgr.RegisterWatchVariable(`PRES.m_kTacticalHUD, 'm_isMenuRaised', self, OnTargetingChanged);

    // Spawn hover text manager eagerly so it's ready before first palette show.
    class'ASSJ_HoverTextManager'.static.GetOrCreate();

    return self;
}

function AwaitFlags() {
    local UIUnitFlagManager      FlagManager;
    local XComTacticalController TC;
    local XGUnit                 ActiveUnit;

    if (`PRES == none || FlagAttempts++ > 100) return;

    FlagManager = `PRES.m_kUnitFlagManager;
    if (FlagManager == none || FlagManager.m_arrFlags.Length == 0) {
        SetTimer(0.5, false, nameof(AwaitFlags));
        return;
    }

    CreateMissingContainers();

    // Seed active unit state in case OnActiveUnitChanged hasn't fired yet (e.g. fresh mission where the observer fires before AwaitFlags completes)
    if (ActiveUnitState == none) {
        TC = XComTacticalController(class'WorldInfo'.static.GetWorldInfo().GetALocalPlayerController());
        if (TC != none) {
            ActiveUnit = TC.GetActiveUnit();
            if (ActiveUnit != none)
                ActiveUnitState = XComGameState_Unit(`XCOMHISTORY.GetGameStateForObjectID(ActiveUnit.ObjectID));
        }
    }

	AutoShowPalette();
}
// ==========================================================================================
// SINGLETON
// ==========================================================================================

static function ASSJ_ShortcutContainerManager GetOrCreate() {
    local ASSJ_ShortcutContainerManager Mgr;

    if (`PRES == none || `PRES.m_kTacticalHUD == none) return none;

    Mgr = ASSJ_ShortcutContainerManager(`PRES.m_kTacticalHUD.GetChild('ASSJ_ShortcutContainerManager', false));
    if (Mgr == none) {
        Mgr = `PRES.m_kTacticalHUD.Spawn(class'ASSJ_ShortcutContainerManager', `PRES.m_kTacticalHUD);
        Mgr.InitPanel('ASSJ_ShortcutContainerManager');
    }
    return Mgr;
}

static function ASSJ_ShortcutContainerManager Get() {
    if (`PRES == none || `PRES.m_kTacticalHUD == none) return none;
    return ASSJ_ShortcutContainerManager(`PRES.m_kTacticalHUD.GetChild('ASSJ_ShortcutContainerManager', false));
}

// ==========================================================================================
// EVENT REGISTRATION
// ==========================================================================================

function RegisterForEvents() {
    local Object ThisObj;
    ThisObj = self;
    `XEVENTMGR.RegisterForEvent(ThisObj, 'OnUnitBeginPlay', OnUnitBeginPlayEvent, ELD_OnVisualizationBlockCompleted);
    `XEVENTMGR.RegisterForEvent(ThisObj, 'PlayerTurnBegun', OnPlayerTurnBegun,    ELD_OnVisualizationBlockCompleted);
    `XEVENTMGR.RegisterForEvent(ThisObj, 'PlayerTurnEnded', OnPlayerTurnEnded,    ELD_OnVisualizationBlockCompleted);
}

// Register all configured palette keys as no-hit-test listeners on self.
// Self is used as the panel so Unregister(self) cleanly removes all at once.
function RegisterPaletteKeyCallbacks() {
    local ASSJ_TacticalInputManager TacInputMgr;
    local name                      Key;

    TacInputMgr = class'ASSJ_TacticalInputManager'.static.GetOrCreate();
    if (TacInputMgr == none) return;

    foreach default.ToggleKeys(Key)
        TacInputMgr.RegisterListener(Key, self, OnPaletteKeyInput, /*Metadata*/, /*bNoHitTest=*/true);
}

static function EventListenerReturn OnUnitBeginPlayEvent(Object EventData, Object EventSource, XComGameState GameState, name EventID, Object CallbackData) {
    local XComGameState_Unit            UnitState;
    local ASSJ_ShortcutContainerManager Mgr;

    UnitState = XComGameState_Unit(EventSource);
    if (UnitState == none) return ELR_NoInterrupt;

    Mgr = Get();
    if (Mgr == none) return ELR_NoInterrupt;

    // Try immediately; if the flag isn't inited yet, CreateMissingContainers on the next PlayerTurnBegun will catch it. For mid-turn drops, defer a retry.
    if (!Mgr.CreateContainerForUnit(UnitState))
        Mgr.SetTimer(0.5, false, nameof(Mgr.CreateMissingContainers)); //required for DropUnit enemies

    return ELR_NoInterrupt;
}

static function EventListenerReturn OnPlayerTurnBegun(Object EventData, Object EventSource, XComGameState GameState, name EventID, Object CallbackData) {
    local ASSJ_ShortcutContainerManager Mgr;
    local XComGameState_Player          PlayerState;

    PlayerState = XComGameState_Player(EventSource);
    if (PlayerState == none || PlayerState.ObjectID != `TACTICALRULES.GetLocalClientPlayerObjectID()) return ELR_NoInterrupt;

    Mgr = Get();
    if (Mgr == none) return ELR_NoInterrupt;

    Mgr.bPlayerTurn = true;
    Mgr.CreateMissingContainers(); // flags rebuild at turn start; recreate any missing
    Mgr.Invalidate();
    return ELR_NoInterrupt;
}

static function EventListenerReturn OnPlayerTurnEnded(Object EventData, Object EventSource, XComGameState GameState, name EventID, Object CallbackData) {
    local ASSJ_ShortcutContainerManager Mgr;
    local XComGameState_Player          PlayerState;

    PlayerState = XComGameState_Player(EventSource);
    if (PlayerState == none || PlayerState.ObjectID != `TACTICALRULES.GetLocalClientPlayerObjectID()) return ELR_NoInterrupt;

    Mgr = Get();
    if (Mgr == none) return ELR_NoInterrupt;

    Mgr.bPlayerTurn = false;
    Mgr.Invalidate();
    return ELR_NoInterrupt;
}

// ==========================================================================================
// VIZ OBSERVER
// ==========================================================================================

simulated event OnVisualizationBlockComplete(XComGameState AssociatedGameState) {
    Invalidate();
}

simulated event OnVisualizationIdle() {}

simulated event OnActiveUnitChanged(XComGameState_Unit NewActiveUnit) {
    ActiveUnitState = NewActiveUnit;
    Invalidate();
}

// ==========================================================================================
// AUTO SHOWING (aka realtime updates)
// ==========================================================================================

// Returns true when all conditions for auto-showing the palette are met.
function bool ShouldAutoShow() {
	return default.bRealtimeMode && bToggledOn && bPlayerTurn && !bTargetingActive;
}

// Shows the palette immediately if ShouldAutoShow, or defers by fDeferSeconds if provided.
function AutoShowPalette(optional float fDeferSeconds) {
	if (!ShouldAutoShow()) return;
	if (fDeferSeconds != 0.0) SetTimer(fDeferSeconds, false, nameof(ShowPalette));
	else                      ShowPalette();
}

// ==========================================================================================
// TARGETING
// ==========================================================================================

function OnTargetingChanged() {
    local bool bNowTargeting;

    // Cross-check GetTargetingMethod against m_isMenuRaised: m_isMenuRaised can get stuck
    // true in edge cases that bypass LowerTargetSystem. The cross-check ensures a stuck
    // flag cannot permanently suppress the palette.
    bNowTargeting = `PRES.m_kTacticalHUD.m_isMenuRaised && `PRES.m_kTacticalHUD.GetTargetingMethod() != none;
    if (bNowTargeting == bTargetingActive) return;

    bTargetingActive = bNowTargeting;
    Invalidate();
}

// ==========================================================================================
// PALETTE KEY INPUT
// ==========================================================================================

// Single callback for all configured palette keys; only responds to press.
function bool OnPaletteKeyInput(UIPanel Panel, name Key, EInputEvent Event, bool bReleaseMatch, Object Metadata) {
    if (Event != IE_Pressed) return false;

	bToggledOn = !bToggledOn;
	if (default.bTogglePersists) class'XComGameState_ASSJ_Toggle'.static.SetToggle(bToggledOn ? 1 : 0); // if persisting, push to gamestate

    if (bToggledOn) ShowPalette();
    else            Invalidate();

	return false;
}

// ==========================================================================================
// INVALIDATION
// ==========================================================================================

// Hides the palette then immediately attempts an auto-show if conditions allow.
// In non-Realtime mode, also clears bToggledOn so the next key press is guaranteed
// to attempt a relevant toggle-on rather than an irrelevant toggle-off
function Invalidate() {
	if (!bRealtimeMode) bToggledOn = false; //reset on each validation when realtime is off
    HideAllContainers();
	AutoShowPalette();
}

// ==========================================================================================
// CONTAINER LIFECYCLE
// ==========================================================================================

function CreateMissingContainers() {
    local UIUnitFlagManager  FlagManager;
    local UIUnitFlag         Flag;
    local XComGameState_Unit UnitState;

    FlagManager = `PRES.m_kUnitFlagManager;
    if (FlagManager == none) return;

    foreach FlagManager.m_arrFlags(Flag) {
        UnitState = XComGameState_Unit(`XCOMHISTORY.GetGameStateForObjectID(Flag.StoredObjectID));
        CreateContainerForUnit(UnitState);
    }
}

function bool CreateContainerForUnit(XComGameState_Unit UnitState) {
    local UIUnitFlag             Flag;
    local ASSJ_ShortcutContainer Container;

    if (UnitState == none) return false;

    Flag = `PRES.m_kUnitFlagManager.GetFlagForObjectID(UnitState.ObjectID);
    if (Flag == none || !Flag.bIsInited) return false;                       // not ready yet
    if (Flag.GetChild('ASSJ_ShortcutContainer', false) != none) return true; // already exists

    Container = Flag.Spawn(class'ASSJ_ShortcutContainer', Flag);
	Container.SetShortcutManager(self);
    Container.InitPanel('ASSJ_ShortcutContainer');
    return true;
}

// ==========================================================================================
// PALETTE CONTROL
// ==========================================================================================

function bool ShowPalette() {
    local UIUnitFlagManager      FlagManager;
    local UIUnitFlag             Flag;
    local ASSJ_ShortcutContainer Container;
    local GameRulesCache_Unit    UnitCache;
	local int                    CountBuilt;

    if (ActiveUnitState == none) return false;

    FlagManager = `PRES.m_kUnitFlagManager;
    if (FlagManager == none) return false;

    if (!`TACTICALRULES.GetGameRulesCache_Unit(ActiveUnitState.GetReference(), UnitCache)) return false;

    foreach FlagManager.m_arrFlags(Flag) {
        Container = ASSJ_ShortcutContainer(Flag.GetChild('ASSJ_ShortcutContainer', false));
        if (Container == none) continue;
        CountBuilt += Container.RebuildPalette(ActiveUnitState, UnitCache) ? 1 : 0;
    }
	
    // In non-Realtime mode, toggle off if nothing built - avoids a stale "on" state
    // where the next toggle press appears to do nothing.
	if (!bRealtimeMode && CountBuilt == 0) bToggledOn = false;

	return CountBuilt > 0;
}

function HideAllContainers() {
    local UIUnitFlagManager      FlagManager;
    local UIUnitFlag             Flag;
    local ASSJ_ShortcutContainer Container;

    FlagManager = `PRES.m_kUnitFlagManager;
    if (FlagManager == none) return;

    foreach FlagManager.m_arrFlags(Flag) {
        Container = ASSJ_ShortcutContainer(Flag.GetChild('ASSJ_ShortcutContainer', false));
        if (Container != none) Container.HidePalette();
    }
}

// Called by ASSJ_ShortcutContainer when an ability icon is clicked.
function OnAbilityClicked(AvailableAction Action, int TargetIdx) {
    local UITacticalHUD_AbilityContainer AbilityHUD;
    local X2TargetingMethod              TargetingMethod;

    AbilityHUD = `PRES.m_kTacticalHUD.m_kAbilityHUD;
    if (AbilityHUD == none) return;

    if (!bRealtimeMode) bToggledOn = false; // makes non-realtime mode more responsive
    Invalidate();                           // hides the palette
	
    // SelectAbilityByAbilityObject raises the shot HUD and initialises the targeting method.
    // DirectSetTarget moves the reticle to our pre-validated target index.
    AbilityHUD.SelectAbilityByAbilityObject(Action);
    TargetingMethod = `PRES.m_kTacticalHUD.GetTargetingMethod();
    if (TargetingMethod != none)
        TargetingMethod.DirectSetTarget(TargetIdx);
}

// ==========================================================================================
// CLEANUP
// ==========================================================================================

simulated event Removed() {
    local Object                    ThisObj;
    local ASSJ_TacticalInputManager TacInputMgr;

    ThisObj = self;
    `XEVENTMGR.UnRegisterFromAllEvents(ThisObj);
    `XCOMVISUALIZATIONMGR.RemoveObserver(self);

    TacInputMgr = class'ASSJ_TacticalInputManager'.static.Get();
    if (TacInputMgr != none) TacInputMgr.UnregisterListener('', self);

    if (TargetingWatch != -1) { WorldInfo.MyWatchVariableMgr.UnRegisterWatchVariable(TargetingWatch); TargetingWatch = -1; }

    FlagAttempts = 0;

    super.Removed();
}

defaultproperties
{
    TargetingWatch = -1
    bAnimateOnInit = false
}