//---------------------------------------------------------------------------------------
//  FILE:    ASSJ_HoverTextManager.uc
//  AUTHOR:  SurferJay
//  PURPOSE: Provides an alternative hover "tooltip" support for any UIPanel.
//
// XCOM's native tooltip API requires the hovered panel (top parent) to process mouse events.
// Children of UIUnitFlag cannot process mouse events, since UIUnitFlag itself ignores them.
// Flipping the parent to process mouse events does not resolve this - the tooltip API still
// refuses to fire. However, these panels DO receive _xmouse/_ymouse data during UI updates,
// which is enough to perform manual hit detection. ASSJ_HoverTextManager exploits this to
// provide a hover tooltip API for panels that the native system would otherwise ignore.
// _xmouse/y_mouse usage was suggested by RustyDios, from code ToxicFrog contributed to UCR.
//
// Note on SpawnParent:
// Specifies an ancestor to spawn HoverContainer on instead of Panel. Use when Panel is buried
// in a hierarchy where siblings at a higher level would render on top of the hover panel.
// HoverContainer spawns on SpawnParent and its position is offset by the accumulated X/Y
// of each level walked from Panel up to SpawnParent, recomputed each time the hover is shown
// to account for movement.
//
// Note on Hover Callbacks:
// SetPanelHoverCallbacks registers optional OnHover/OnUnhover delegates. OnHover fires when
// the hover panel is actually shown (after the spawn queue delay), not at the moment of mouse
// entry - this prevents callback spam during rapid mouse movement. OnUnhover fires at the
// start of HideCurrentHoverPanel. Both are cleared automatically when ClearPanelHoverText
// removes the entry.
//
// TODO: Add an option to split the X/Y padding for people not using <p align='CENTER'/>
//---------------------------------------------------------------------------------------
class ASSJ_HoverTextManager extends UIPanel config(BDSJNullConfig);

// == Hover Entry =======================================================================
struct HoverEntry {
	var UIPanel                       Panel;          // The panel that will show HoverText when hovered
	var int                           UnitID;         // ObjectID of the unitstate that owns this panel; -1 if none; used for active-only filtering
    var UIPanel                       SpawnParent;    // if set, HoverContainer spawns here with accumulated offset; else spawns on Panel
	var string                        Text;
	var delegate<HoverTextDelegate>   TextFn;
	var string                        Side;
	var int                           OffsetX;
	var int                           OffsetY;
	var int                           PaddingX;
	var int                           PaddingY;
	var int                           Alpha;
	var bool                          bAddShadow;
	var Object                        Metadata;        // optional; is passed to TextFn on the callback
	var delegate<HoverDelegate>       OnHoverFn;       // optional; fires when hover panel is shown (after queue delay)
	var delegate<HoverDelegate>       OnUnhoverFn;     // optional; fires at the start of HideCurrentHoverPanel
};
var array<HoverEntry> HoverEntries;       // all registered panels and their hover config; drives CheckAllIconsForHover
var UIPanel           CurrentHoverPanel;  // the panel whose hover is currently showing; none if nothing is showing
var UIPanel           PendingSpawnParent; // SpawnParent of the in-flight ShowHoverPanel call; held for OnHoverTextSizeRealized
var UIPanel           PendingHoverPanel;  // panel being hovered in the in-flight call; held for GetPanelDimensions in OnHoverTextSizeRealized
var HoverEntry        PendingHoverEntry;  // full entry of the in-flight call; held for side/offset/padding in OnHoverTextSizeRealized
var int               PendingOffsetX;     // accumulated X offset walked from Panel up to SpawnParent; computed in ShowHoverPanel, applied in OnHoverTextSizeRealized
var int               PendingOffsetY;     // accumulated Y offset walked from Panel up to SpawnParent; computed in ShowHoverPanel, applied in OnHoverTextSizeRealized
var config bool       bShowActiveOnly;    // if true, CheckAllIconsForHover filters to panels owned by the delegate-returned active unit only

// == Container Cache ===================================================================
struct HoverCacheEntry {
	var UIPanel    SpawnParent;    // parent the container was spawned on; used for targeted removal
	var UIPanel    HoverContainer; // the spawned container panel; none until timer fires and spawn occurs
	var HoverEntry Entry;          // full entry that drove this spawn; Entry.Panel is the hovered panel
};
var array<HoverCacheEntry> HoverCache;   // all live (or pending) HoverContainers; flushed before each new spawn

// == Spawn Queue =======================================================================
// Single pending entry; stomped on each new hover hit. Timer fires the actual spawn.
var HoverCacheEntry PendingCache;        // queued spawn data; HoverContainer is none until promoted
var bool            bHasPendingCache;    // true when PendingCache is waiting for its timer

// == Watch Variables ===================================================================
var int ActiveUnitObjectID; // cached from m_kActiveUnit watch; -1 if none
var int ActiveUnitWatch;    // watch handle for cleanup

// == Delegates =========================================================================
delegate string  HoverTextDelegate  (UIPanel Panel, Object Metadata); // used to retrieve dynamic HoverText
delegate         HoverDelegate      (UIPanel Panel); // used for OnHover/OnUnhover callbacks


// ==========================================================================================
// INITIALIZATION
// ==========================================================================================

// NOTE: Do not register watch variable in InitPanel, as PC will be none there; it's too soon
simulated function OnInit() {
    super.OnInit();
	if (ActiveUnitWatch == -1) ActiveUnitWatch = WorldInfo.MyWatchVariableMgr.RegisterWatchVariable(XComTacticalController(PC), 'm_kActiveUnit', self, OnActiveUnitChanged);
    
    // Seed initial value - m_kActiveUnit may not be set yet on save load, so retry via timer
    if (XComTacticalController(PC).GetActiveUnit() != none) OnActiveUnitChanged();
    else SetTimer(0.25, true, nameof(TryInitActiveUnit));
}

function TryInitActiveUnit() {
    if (XComTacticalController(PC).GetActiveUnit() == none) return;
    OnActiveUnitChanged();
    ClearTimer(nameof(TryInitActiveUnit));
}

// ==========================================================================================
// SINGLETON
// ==========================================================================================

static function ASSJ_HoverTextManager GetOrCreate() {
	local ASSJ_HoverTextManager Manager;

	if (`PRES == none || `PRES.m_kTacticalHUD == none) return none;

	Manager = ASSJ_HoverTextManager(`PRES.m_kTacticalHUD.GetChild('ASSJ_HoverTextManager', false));
	if (Manager == none) {
		Manager = `PRES.m_kTacticalHUD.Spawn(class'ASSJ_HoverTextManager', `PRES.m_kTacticalHUD);
		Manager.InitPanel('ASSJ_HoverTextManager');
	}
	return Manager;
}

// Returns the manager if it exists; never creates one. Use during teardown paths
// where spawning a new manager would be incorrect (e.g. BDSJ_UIIcon.Removed).
static function ASSJ_HoverTextManager Get() {
	if (`PRES == none || `PRES.m_kTacticalHUD == none) return none;
	return ASSJ_HoverTextManager(`PRES.m_kTacticalHUD.GetChild('ASSJ_HoverTextManager', false));
}

// ==========================================================================================
// HOVER TEXT API
// ==========================================================================================

function SetPanelHoverText(
	UIPanel Panel, string Text, string Side, int OffsetX, int OffsetY, int PaddingX, int PaddingY, int MyAlpha, bool bMyAddShadow, UIPanel MySpawnParent, int UnitID
) {
	local HoverEntry Entry;
	local int        Idx;

	Idx = FindEntry(Panel);
	if (Idx == INDEX_NONE) {
		Entry.Panel       = Panel;
		Entry.UnitID      = UnitID > 0 ? UnitID : -1;
		Entry.SpawnParent = NormalizeSpawnParent(MySpawnParent, Panel);
		Entry.Text        = Text;
		Entry.TextFn      = none;
		Entry.Side        = Side;
		Entry.OffsetX     = OffsetX;
		Entry.OffsetY     = OffsetY;
		Entry.PaddingX    = PaddingX;
		Entry.PaddingY    = PaddingY;
		Entry.Alpha       = MyAlpha;
		Entry.bAddShadow  = bMyAddShadow;
		HoverEntries.AddItem(Entry);
	} else {
		HoverEntries[Idx].UnitID      = UnitID > 0 ? UnitID : -1;
		HoverEntries[Idx].SpawnParent = NormalizeSpawnParent(MySpawnParent, Panel);
		HoverEntries[Idx].Text        = Text;
		HoverEntries[Idx].TextFn      = none;
		HoverEntries[Idx].Side        = Side;
		HoverEntries[Idx].OffsetX     = OffsetX;
		HoverEntries[Idx].OffsetY     = OffsetY;
		HoverEntries[Idx].PaddingX    = PaddingX;
		HoverEntries[Idx].PaddingY    = PaddingY;
		HoverEntries[Idx].Alpha       = MyAlpha;
		HoverEntries[Idx].bAddShadow  = bMyAddShadow;
	}

	if (!Panel.bProcessesMouseEvents) {
		Panel.bProcessesMouseEvents = true;
		Panel.ProcessMouseEvents();
	}
	
	if (CurrentHoverPanel == Panel) HideHoverPanel(Panel); // if currently hovered, hide it to force it to update to new text
	if (HoverEntries.Length == 1) `PRES.SubscribeToUIUpdate(CheckAllIconsForHover);
}

function SetPanelHoverTextFn(
    UIPanel Panel, delegate<HoverTextDelegate> TextFn, string Side, int OffsetX, int OffsetY,int PaddingX,
	int PaddingY, int MyAlpha, bool bMyAddShadow, UIPanel MySpawnParent, int UnitID, Object Metadata
) {
	local HoverEntry Entry;
	local int        Idx;

	Idx = FindEntry(Panel);
	if (Idx == INDEX_NONE) {
		Entry.Panel       = Panel;
		Entry.UnitID      = UnitID > 0 ? UnitID : -1;
		Entry.SpawnParent = NormalizeSpawnParent(MySpawnParent, Panel);
		Entry.Text        = "";
		Entry.TextFn      = TextFn;
		Entry.Side        = Side;
		Entry.OffsetX     = OffsetX;
		Entry.OffsetY     = OffsetY;
		Entry.PaddingX    = PaddingX;
		Entry.PaddingY    = PaddingY;
		Entry.Alpha       = MyAlpha;
		Entry.bAddShadow  = bMyAddShadow;
		Entry.Metadata    = Metadata;
		HoverEntries.AddItem(Entry);
	} else {
		HoverEntries[Idx].UnitID      = UnitID > 0 ? UnitID : -1;
		HoverEntries[Idx].SpawnParent = NormalizeSpawnParent(MySpawnParent, Panel);
		HoverEntries[Idx].Text        = "";
		HoverEntries[Idx].TextFn      = TextFn;
		HoverEntries[Idx].Side        = Side;
		HoverEntries[Idx].OffsetX     = OffsetX;
		HoverEntries[Idx].OffsetY     = OffsetY;
		HoverEntries[Idx].PaddingX    = PaddingX;
		HoverEntries[Idx].PaddingY    = PaddingY;
		HoverEntries[Idx].Alpha       = MyAlpha;
		HoverEntries[Idx].bAddShadow  = bMyAddShadow;
		HoverEntries[Idx].Metadata    = Metadata;
	}

	if (!Panel.bProcessesMouseEvents) {
		Panel.bProcessesMouseEvents = true;
		Panel.ProcessMouseEvents();
	}

	if (CurrentHoverPanel == Panel) HideHoverPanel(Panel); // if currently hovered, hide it to force it to update to new text
	if (HoverEntries.Length == 1) `PRES.SubscribeToUIUpdate(CheckAllIconsForHover);
}

// Registers optional hover delegates for a panel. The panel must already be registered
// via SetPanelHoverText or SetPanelHoverTextFn. Any delegate may be none.
// OnHover    - fires when the hover panel is shown (after spawn queue delay).
// OnUnhover  - fires at the start of HideCurrentHoverPanel.
function SetPanelHoverCallbacks(UIPanel Panel, delegate<HoverDelegate> OnHoverFn, delegate<HoverDelegate> OnUnhoverFn) {
	local int Idx;

	Idx = FindEntry(Panel);
	if (Idx == INDEX_NONE) return;

	HoverEntries[Idx].OnHoverFn       = OnHoverFn;
	HoverEntries[Idx].OnUnhoverFn     = OnUnhoverFn;
}

// Clears all hover delegates for a panel without removing the hover text entry.
function ClearPanelHoverCallbacks(UIPanel Panel) {
	local int Idx;

	Idx = FindEntry(Panel);
	if (Idx == INDEX_NONE) return;

	HoverEntries[Idx].OnHoverFn   = none;
	HoverEntries[Idx].OnUnhoverFn = none;
}

// Validates that SpawnParent is a reachable ancestor of Panel. If none is provided or the walk fails to find it, falls back to Panel so ShowHoverPanel's offset walk is a no-op
static function UIPanel NormalizeSpawnParent(UIPanel SpawnParent, UIPanel Panel) {
	local UIPanel Current;

	if (SpawnParent == none || SpawnParent == Panel) return Panel;

	Current = UIPanel(Panel.Owner);
	while (Current != none) {
		if (Current == SpawnParent) return SpawnParent;
		Current = UIPanel(Current.Owner);
	}

	`log("ASSJ_HoverTextManager: SpawnParent is not an ancestor of Panel " $ Panel.MCPath $ " - falling back to Panel",, 'WOTCAbilityShortcuts');
	return Panel;
}

function ClearPanelHoverText(UIPanel Panel) {
	local int Idx;

	Idx = FindEntry(Panel);
	if (Idx != INDEX_NONE) ClearPanelHoverTextAt(Idx);
}

function ClearPanelHoverTextAt(int Idx) {
	if (CurrentHoverPanel == HoverEntries[Idx].Panel) HideCurrentHoverPanel();

	HoverEntries.Remove(Idx, 1);
	if (HoverEntries.Length == 0) `PRES.UnsubscribeToUIUpdate(CheckAllIconsForHover);
}

function int FindEntry(UIPanel Panel) {
	local int i;
	for (i = 0; i < HoverEntries.Length; i++)
		if (HoverEntries[i].Panel == Panel) return i;
	return INDEX_NONE;
}

// ==========================================================================================
// BOUNDS / DIMENSION HELPERS
// ==========================================================================================

function GetHoverBounds(UIPanel Panel, out float Left, out float Right, out float Top, out float Bottom) {
	if (UIIcon(Panel) != none) { //Note, hitbox detection like this is slightly off - up and to the left - so we massage it here in a general way
		Left   = Panel.Width  * 0.156; // values taken from SMTASJ testing
		Right  = Panel.Width  * 1.25;
		Top    = Panel.Height * 0.0625;
		Bottom = Panel.Height * 1.156;
	} else {
		Left   = 0;
		Right  = Panel.Width;
		Top    = 0;
		Bottom = Panel.Height;
	}
}

function GetPanelDimensions(UIPanel Panel, out int W, out int H) {
	// Guard against accessing destroyed panels with flash (would throw flash errors)
	if (Panel == none || Panel.bIsRemoved || !Panel.bIsInited) return;

	// UIIcons
	else if (UIIcon(Panel) != none) {
		W = Movie.GetVariableNumber(Panel.MCPath $ ".iconWidth");
		H = Movie.GetVariableNumber(Panel.MCPath $ ".iconHeight");
	}

	// UITexts
	else if (UIText(Panel) != none) {
		W = Movie.GetVariableNumber(Panel.MCPath $ ".text.textWidth");
		H = Movie.GetVariableNumber(Panel.MCPath $ ".text.textHeight");
	}
	
	// General
	else {
		W = Panel.Width;
		H = Panel.Height;
	}
}

// ==========================================================================================
// ACTIVE-UNIT MODE
// ==========================================================================================

function OnActiveUnitChanged() {
    local XComTacticalController TC;
    local XGUnit                 ActiveUnit;

    TC = XComTacticalController(class'WorldInfo'.static.GetWorldInfo().GetALocalPlayerController());
	if (TC != none) ActiveUnit = TC.GetActiveUnit();
	ActiveUnitObjectID = ActiveUnit != none ? ActiveUnit.ObjectID : -1;
}

// ==========================================================================================
// PER-FRAME HOVER CHECK
// ==========================================================================================

function CheckAllIconsForHover() {
	local int                         i;
	local HoverEntry                  Entry;
	local float                       MouseX, MouseY, Left, Right, Top, Bottom;
	local delegate<HoverTextDelegate> TextFn;
	local string                      HoverText;

	// Pause if the game is paused
	if (WorldInfo != none && WorldInfo.Pauser != none) return;

	for (i = HoverEntries.Length - 1; i >= 0; i--) {
		Entry = HoverEntries[i];

		// Clear destroyed panels
		if (Entry.Panel == none || Entry.Panel.bIsRemoved || (Entry.SpawnParent != none && Entry.SpawnParent.bIsRemoved)) {
			ClearPanelHoverTextAt(i);
			continue;
		}

		// Skip panels that are not ready (Flash would spam errors if we try processing them)
		if (!Entry.Panel.bIsInited || !Entry.Panel.bIsVisible) continue;
		
		// Skip if filtering for active unit and this panel is not owned by it
		if (default.bShowActiveOnly && Entry.UnitID != ActiveUnitObjectID) continue;

		MouseX = Movie.GetVariableNumber(Entry.Panel.MCPath $ "._xmouse");
		MouseY = Movie.GetVariableNumber(Entry.Panel.MCPath $ "._ymouse");

		GetHoverBounds(Entry.Panel, Left, Right, Top, Bottom);

		if (MouseX >= Left && MouseY >= Top && MouseX <= Right && MouseY <= Bottom) {
			// Skip if already processed
			if (CurrentHoverPanel == Entry.Panel) return;

			// Queue new hover; stomp any previous pending spawn
			HideCurrentHoverPanel();
			TextFn = Entry.TextFn;
			if (TextFn != none) HoverText = TextFn(Entry.Panel, Entry.Metadata);
			else                HoverText = Entry.Text;
			QueueHoverPanel(Entry, HoverText);
			CurrentHoverPanel = Entry.Panel;
			return;
		}
	}

	// Nothing is hovered; clear current hover and any pending spawn
	if (CurrentHoverPanel != none) HideCurrentHoverPanel();
}

// ==========================================================================================
// SPAWN QUEUE
// ==========================================================================================

// Stomps whatever was pending and (re)starts the 0.1s delay before the actual spawn.
// This prevents flash from being flooded with realize callbacks when the mouse moves
// rapidly across multiple hover panels in quick succession. OnHover callbacks are also
// gated behind this delay for the same reason.
function QueueHoverPanel(HoverEntry Entry, string Text) {
	local HoverCacheEntry Queued;

	Queued.SpawnParent    = Entry.SpawnParent;
	Queued.HoverContainer = none; // not spawned yet
	Queued.Entry          = Entry;
	Queued.Entry.Text     = Text; // bake resolved text (TextFn already called by caller)

	PendingCache     = Queued;
	bHasPendingCache = true;

	// SetTimer with a new duration resets the countdown, stomping any prior pending timer
	SetTimer(0.1, false, nameof(FirePendingHoverPanel));
}

function ClearPendingHoverPanel() {
	bHasPendingCache = false;
	ClearTimer(nameof(FirePendingHoverPanel));
}

function FirePendingHoverPanel() {
	local delegate<HoverDelegate> OnHoverFn;

	if (!bHasPendingCache) return;
	bHasPendingCache = false;
	ShowHoverPanel(PendingCache);

	// Fire OnHover callback after the panel is shown
	OnHoverFn = PendingCache.Entry.OnHoverFn;
	if (OnHoverFn != none) OnHoverFn(PendingCache.Entry.Panel);
}

// ==========================================================================================
// CONTAINER CACHE
// ==========================================================================================

// Removes and destroys every entry in the cache. Called before each new spawn to guarantee
// only one HoverContainer exists at a time.
function FlushHoverCache() {
	local int i;
	for (i = 0; i < HoverCache.Length; i++) {
		if (HoverCache[i].HoverContainer != none && !HoverCache[i].HoverContainer.bIsRemoved)
			HoverCache[i].HoverContainer.Remove();
	}
	HoverCache.Length = 0;
}

// Removes the cache entry associated with a given panel and destroys its HoverContainer.
// Pass the Panel from HoverEntry (i.e. Entry.Panel), not the HoverContainer itself.
function RemoveCacheEntryForPanel(UIPanel Panel) {
	local int i;
	for (i = 0; i < HoverCache.Length; i++) {
		if (HoverCache[i].Entry.Panel == Panel) {
			if (HoverCache[i].HoverContainer != none && !HoverCache[i].HoverContainer.bIsRemoved)
				HoverCache[i].HoverContainer.Remove();
			HoverCache.Remove(i, 1);
			return;
		}
	}
}

// ==========================================================================================
// HOVER PANEL
// ==========================================================================================

function ShowHoverPanel(HoverCacheEntry CacheEntry) {
	local UIPanel Current;
	local UIPanel HoverContainer;
	local UIBGBox HoverBG;
	local UIText  HoverText;

	if (CacheEntry.Entry.Text == "") return;

	// Flush any surviving containers before spawning a new one
	FlushHoverCache();

	// Walk from Panel up to SpawnParent, accumulating position offset for each level crossed
	PendingOffsetX = 0; PendingOffsetY = 0;
	if (CacheEntry.Entry.Panel != CacheEntry.SpawnParent) {
		Current = CacheEntry.Entry.Panel;
		while (Current != none && Current != CacheEntry.SpawnParent) {
			PendingOffsetX += Current.X;
			PendingOffsetY += Current.Y;
			Current = UIPanel(Current.Owner);
		}
	}

	HoverContainer = CacheEntry.SpawnParent.Spawn(class'UIPanel', CacheEntry.SpawnParent);
	HoverContainer.InitPanel('BDSJ_HoverPanel');
	HoverContainer.MC.FunctionNum("swapDepths", 9999); // this won't work for this use case, since the other element is often not a same-level sibling

	HoverBG = HoverContainer.Spawn(class'UIBGBox', HoverContainer);
	HoverBG.InitBG('BDSJ_HoverBG', 0, 0, 10, 20);
	HoverBG.SetAlpha(CacheEntry.Entry.Alpha);

	HoverText = HoverContainer.Spawn(class'UIText', HoverContainer);
	HoverText.InitText('BDSJ_HoverText');

	// Register in cache before the realize callback fires
	CacheEntry.HoverContainer = HoverContainer;
	HoverCache.AddItem(CacheEntry);

	HoverText.SetHtmlText(CacheEntry.Entry.Text, OnHoverTextSizeRealized);
	
	PendingSpawnParent = CacheEntry.SpawnParent;        // for cache lookup in OnHoverTextSizeRealized
	PendingHoverPanel  = CacheEntry.Entry.Panel;        // for GetPanelDimensions - the icon being hovered
	PendingHoverEntry  = CacheEntry.Entry;
}

private function HideHoverPanel(UIPanel Panel) {
	ClearPendingHoverPanel();
	RemoveCacheEntryForPanel(Panel);
	if (CurrentHoverPanel == Panel) CurrentHoverPanel = none;
}

// External entry point for subscribers to leverage
function HideHoverPanelIfCurrent(UIPanel Panel) {
	if (CurrentHoverPanel == Panel) HideCurrentHoverPanel();
}

function HideCurrentHoverPanel() {
	local int                     Idx;
	local delegate<HoverDelegate> OnUnhoverFn;

    if (CurrentHoverPanel == none) return;

	// Fire OnUnhover before hiding
	Idx = FindEntry(CurrentHoverPanel);
	if (Idx != INDEX_NONE) {
		OnUnhoverFn = HoverEntries[Idx].OnUnhoverFn;
		if (OnUnhoverFn != none) OnUnhoverFn(CurrentHoverPanel);
	}

    HideHoverPanel(CurrentHoverPanel);
    CurrentHoverPanel = none;
}

// ==========================================================================================
// SIZE REALIZED
// ==========================================================================================

function OnHoverTextSizeRealized() {
	local UIPanel        HoverContainer;
	local UIBGBox        HoverBG;
	local UIText         HoverText;
	local int            i;
	local int            TextW, TextH, PanelW, PanelH, PanelX, PanelY, PadW, PadH, PaddedW, PaddedH;
	
    // SpawnParent was recycled/removed under us - abort and clean up pending vars
    if (PendingSpawnParent == none || PendingSpawnParent.bIsRemoved) {
        PendingSpawnParent = none;
        PendingHoverPanel  = none;
        return;
    }

	// Find the HoverContainer via cache rather than GetChild
	if (PendingHoverPanel != none) {
		for (i = 0; i < HoverCache.Length; i++) {
			if (HoverCache[i].Entry.Panel == PendingHoverPanel) {
				HoverContainer = HoverCache[i].HoverContainer;
				break;
			}
		}
	}
	if (HoverContainer == none) return;

	HoverBG   = UIBGBox(HoverContainer.GetChild('BDSJ_HoverBG',   false));
	HoverText = UIText (HoverContainer.GetChild('BDSJ_HoverText', false));
	if (HoverBG == none || HoverText == none) return;

	TextW = Movie.GetVariableNumber(HoverText.MCPath $ ".text.textWidth");
	TextH = Movie.GetVariableNumber(HoverText.MCPath $ ".text.textHeight");
	GetPanelDimensions(PendingHoverPanel, PanelW, PanelH);

	PadW    = 8 + PendingHoverEntry.PaddingX;
	PadH    = 4 + PendingHoverEntry.PaddingY;
	PaddedW = TextW + PadW;
	PaddedH = TextH + PadH;

	HoverText.SetWidth(PaddedW);                           // will cause SetHtmlText to center it within these bounds (it will only horizontally center it)
	HoverText.OnTextSizeRealized = none;                   // unsets the delegate (setHtmlText(,none) won't unset it)
	HoverText.SetHtmlText(HoverText.HtmlText, none, true); // true forces it to re-process the same string again
	HoverText.SetPosition(0, 1);                           // it needs a tiny bump down to make it roughly vertically center text within the bg box

	HoverBG.SetSize(PaddedW, PaddedH);

	switch (Caps(PendingHoverEntry.Side)) {
		case "TOP":
			PanelX = (PanelW / 2) - (PaddedW / 2) + PendingHoverEntry.OffsetX;
			PanelY = -PaddedH + PendingHoverEntry.OffsetY;
			break;
		case "BOTTOM":
			PanelX = (PanelW / 2) - (PaddedW / 2) + PendingHoverEntry.OffsetX;
			PanelY = PanelH + PendingHoverEntry.OffsetY;
			break;
		case "LEFT":
			PanelX = -PaddedW + PendingHoverEntry.OffsetX;
			PanelY = (PanelH / 2) - (PaddedH / 2) + PendingHoverEntry.OffsetY;
			break;
		case "RIGHT":
			PanelX = PanelW + PendingHoverEntry.OffsetX;
			PanelY = (PanelH / 2) - (PaddedH / 2) + PendingHoverEntry.OffsetY;
			break;
	}

	if (PendingHoverEntry.bAddShadow) AddShadowToTextField(HoverText);
	
	HoverContainer.SetPosition(PanelX + PendingOffsetX, PanelY + PendingOffsetY);
	PendingSpawnParent = none;
	PendingHoverPanel  = none;
}

// ==========================================================================================
// HELPERS
// ==========================================================================================

static function AddShadowToTextField(UIText Text) {
	Text.Movie.SetVariableString(string(Text.MCPath) $ ".text.shadowStyle"   , "s{0,0}{0,0){0,0}t{0,0}");
	Text.Movie.SetVariableNumber(string(Text.MCPath) $ ".text.shadowColor"   , 656896);
	Text.Movie.SetVariableNumber(string(Text.MCPath) $ ".text.shadowBlurX"   , 2);
	Text.Movie.SetVariableNumber(string(Text.MCPath) $ ".text.shadowBlurY"   , 2);
	Text.Movie.SetVariableNumber(string(Text.MCPath) $ ".text.shadowStrength", 15);
	Text.Movie.SetVariableNumber(string(Text.MCPath) $ ".text.shadowAngle"   , 0);
	Text.Movie.SetVariableNumber(string(Text.MCPath) $ ".text.shadowAlpha"   , 0.75);
	Text.Movie.SetVariableNumber(string(Text.MCPath) $ ".text.shadowDistance", 0);
}

// ==========================================================================================
// CLEANUP
// ==========================================================================================

simulated function Removed() {
    ClearTimer(nameof(TryInitActiveUnit));
    ClearPendingHoverPanel();

    if (ActiveUnitWatch != -1) { WorldInfo.MyWatchVariableMgr.UnRegisterWatchVariable(ActiveUnitWatch); ActiveUnitWatch = -1; }

    FlushHoverCache();

    if (HoverEntries.Length > 0) `PRES.UnsubscribeToUIUpdate(CheckAllIconsForHover);

    super.Removed();
}

defaultproperties
{
	ActiveUnitWatch  = -1
	bHasPendingCache = false
}