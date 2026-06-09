//---------------------------------------------------------------------------------------
//  FILE:    ASSJ_TacticalInputManager.uc
//  AUTHOR:  SurferJay
//  PURPOSE: Generic tactical input listener API. Wraps XComTacticalInput.OnReceivedNativeInputKey
//           so that any caller can register for raw key events without subclassing or
//           fighting the Navigator system.
//
//  Upgraded from ASSJ_TacticalInputManager with dynamic consume and bReleaseOnly now optional.
//
//  SPAWN POINT:
//  - Spawned lazily on first use via GetOrCreate().
//  - Patched in InitPanel(); unpatched in Removed().
//
//  REGISTRATION:
//  - RegisterListener(Key, Panel, OnFired, Metadata, bNoHitTest)
//  - UnregisterListener(Key, Panel, OnFired)
//
//  INPUT HOOK:
//  - Wraps XComTacticalInput.OnReceivedNativeInputKey in InitPanel().
//  - Restores previous delegate in Removed().
//  - Consumes input only when a matching listener returns true; otherwise chains through.
//
//  SINGLETON:
//  - Spawned as a child of UITacticalHUD.
//  - GetOrCreate() / Get() for lifecycle management.
//---------------------------------------------------------------------------------------
class ASSJ_TacticalInputManager extends UIPanel;

// == Listener Entry ====================================================================
struct ListenerEntry {
	var UIPanel              Panel;        // registered hit target
	var name                 Key;          // key to listen for; '' = any key
	var delegate<ListenerFn> OnFired;      // callback to fire when hittest succeeds (or is skipped)
	var Object               Metadata;     // caller-defined; cast to expected type in callback
	var bool                 bNoHitTest;   // if true, fires on key match alone without spatial hit test
};
var array<ListenerEntry> Listeners;

// == Press State =======================================================================
// Tracks which panel (if any) passed the hit test on IE_Pressed for each key.
// A click is only confirmed if the same panel also passes on IE_Released,
// matching standard click semantics and preventing drag-release false positives.
struct PressState {
	var name    Key;
	var UIPanel Panel; // none if no panel was hit on press
};
var array<PressState> PressedPanels;

// == Input Chaining ====================================================================
// We wrap XComTacticalInput.OnReceivedNativeInputKey rather than replacing it.
// PreviousInputKey holds the prior delegate so we can restore it on Removed()
// and chain through it on every non-consumed event.
var delegate<InputKeyDelegate> PreviousInputKey;
delegate bool InputKeyDelegate(int ControllerId, name Key, EInputEvent Event, float AmountDepressed, bool bGamepad);

// == Delegate ==========================================================================
delegate bool ListenerFn(UIPanel Panel, name Key, EInputEvent Event, bool bReleaseMatch, Object Metadata);

// ==========================================================================================
// SINGLETON
// ==========================================================================================

static function ASSJ_TacticalInputManager GetOrCreate() {
	local ASSJ_TacticalInputManager Mgr;

	if (`PRES == none || `PRES.m_kTacticalHUD == none) return none;

	Mgr = ASSJ_TacticalInputManager(`PRES.m_kTacticalHUD.GetChild('ASSJ_TacticalInputManager', false));
	if (Mgr == none) {
		Mgr = `PRES.m_kTacticalHUD.Spawn(class'ASSJ_TacticalInputManager', `PRES.m_kTacticalHUD);
		Mgr.InitPanel('ASSJ_TacticalInputManager');
	}
	return Mgr;
}

static function ASSJ_TacticalInputManager Get() {
	if (`PRES == none || `PRES.m_kTacticalHUD == none) return none;
	return ASSJ_TacticalInputManager(`PRES.m_kTacticalHUD.GetChild('ASSJ_TacticalInputManager', false));
}

// ==========================================================================================
// INITIALIZATION / CLEANUP
// ==========================================================================================

simulated function UIPanel InitPanel(optional name InitName, optional name InitLibID) {
	local XComTacticalInput TI;

	super.InitPanel(InitName, InitLibID);

	// Wrap the existing delegate rather than replacing it so other mods in the chain
	// are preserved. PreviousInputKey is restored in Removed().
	TI = XComTacticalInput(PC.PlayerInput);
	if (TI != none) {
		PreviousInputKey            = TI.OnReceivedNativeInputKey;
		TI.OnReceivedNativeInputKey = OnInputKey;
	}

	return self;
}

// Theoretically runs when TacticalHUD is destroyed, though I haven't seen it run tactical-to-tactical. Works anyway w/o CTD.
simulated event Removed() {
	local XComTacticalInput TI;

	TI = XComTacticalInput(PC.PlayerInput);
	if (TI != none) {
		// Restore the prior delegate so anything that was chained before us still works.
		TI.OnReceivedNativeInputKey = PreviousInputKey;
		PreviousInputKey            = none;
	}

	Listeners.Length     = 0;
	PressedPanels.Length = 0;

	super.Removed();
}

// ==========================================================================================
// INPUT HOOK
// ==========================================================================================

function bool OnInputKey(int ControllerId, name Key, EInputEvent Event, float AmountDepressed, bool bGamepad) {
	local UIPanel              HitPanel;
	local int                  i;
	local delegate<ListenerFn> Fn;
	local bool                 bShouldConsume;

	// Don't process input while paused - pass straight through.
	if (WorldInfo != none && WorldInfo.Pauser != none) {
		if (PreviousInputKey != none)
			return PreviousInputKey(ControllerId, Key, Event, AmountDepressed, bGamepad);
		return false;
	}

	// Fire bNoHitTest listeners directly on key match - no spatial check, no press-state tracking.
	for (i = 0; i < Listeners.Length; i++) {
		if (!Listeners[i].bNoHitTest)                          continue; // skip panels listening to hit tests
		if (Listeners[i].Key != '' && Listeners[i].Key != Key) continue; // skip keys not owned by a bNoHitTest listener
		Fn = Listeners[i].OnFired;
		if (Fn != none && Fn(Listeners[i].Panel, Key, Event, false, Listeners[i].Metadata)) return true; // consume it
	}

	// detect if a panel was pressed or released, and store hit panel on each press
	if (Event == IE_Pressed || Event == IE_Released) HitPanel = GetHitPanel(Key);
	if (Event == IE_Pressed                        ) StorePressedPanel(Key, HitPanel); // store even if none - clears any stale press for this key

	// Compute hit tests, consuming as applicable
	if (HitPanel != none && FireListenerFn(HitPanel, Key, Event)) bShouldConsume= true; // track deferred consumption
	if (Event == IE_Released) ClearPressedPanel(Key); // always clear on release
	if (bShouldConsume) return true; // deferred to always ClearPressedPanel as needed

	// Chain through - not consumed.
	if (PreviousInputKey != none)
		return PreviousInputKey(ControllerId, Key, Event, AmountDepressed, bGamepad);

	return false;
}

// ==========================================================================================
// PRESS STATE
// ==========================================================================================

function StorePressedPanel(name Key, UIPanel Panel) {
	local int i;

	// Update the existing entry for this key rather than accumulating duplicates.
	// A second press before release (e.g. held key repeat) overwrites, not stacks.
	for (i = 0; i < PressedPanels.Length; i++) {
		if (PressedPanels[i].Key != Key) continue;
		PressedPanels[i].Panel = Panel;
		return;
	}

	PressedPanels.Add(1);
	PressedPanels[PressedPanels.Length - 1].Key   = Key;
	PressedPanels[PressedPanels.Length - 1].Panel = Panel;
}

function UIPanel GetPressedPanel(name Key) {
	local int i;
	for (i = 0; i < PressedPanels.Length; i++)
		if (PressedPanels[i].Key == Key) return PressedPanels[i].Panel;
	return none;
}

function ClearPressedPanel(name Key) {
	local int i;
	for (i = 0; i < PressedPanels.Length; i++) {
		if (PressedPanels[i].Key != Key) continue;
		PressedPanels.Remove(i, 1);
		return;
	}
}

// ==========================================================================================
// REGISTRATION
// ==========================================================================================

function RegisterListener(name Key, UIPanel Panel, delegate<ListenerFn> OnFired, optional Object Metadata, optional bool bNoHitTest) {
	local ListenerEntry Entry;
	local int           i;

	// Update existing entry for this panel+key+delegate triple rather than adding a duplicate.
	for (i = 0; i < Listeners.Length; i++) {
		if (Listeners[i].Panel != Panel || Listeners[i].Key != Key || Listeners[i].OnFired != OnFired) continue;
		Listeners[i].Metadata     = Metadata;
		Listeners[i].bNoHitTest   = bNoHitTest;
		return;
	}

	Entry.Panel        = Panel;
	Entry.Key          = Key;
	Entry.OnFired      = OnFired;
	Entry.Metadata     = Metadata;
	Entry.bNoHitTest   = bNoHitTest;
	Listeners.AddItem(Entry);
}

// Removes entries matching any combination of Panel, Key, and delegate.
// Omit any parameter to broaden the match.
function UnregisterListener(optional name Key, optional UIPanel Panel, optional delegate<ListenerFn> OnFired) {
	local int i;

	if (Panel == none && Key == '' && OnFired == none) return; // no-op guard: omitting all params would nuke everything

	for (i = Listeners.Length - 1; i >= 0; i--)
		if ((Panel   == none || Listeners[i].Panel   == Panel  )
		&&  (Key     == ''   || Listeners[i].Key     == Key    )
		&&  (OnFired == none || Listeners[i].OnFired == OnFired))
			Listeners.Remove(i, 1);
}

// ==========================================================================================
// HIT DETECTION
// ==========================================================================================

function UIPanel GetHitPanel(name Key) {
	local int   i;
	local float MouseX, MouseY, Left, Right, Top, Bottom;

	// Iterate in reverse so later-registered (topmost) panels win on overlap,
	// and so Remove() during iteration is safe.
	for (i = Listeners.Length - 1; i >= 0; i--) {
		// Skip bNoHitTest entries - they never participate in hit testing.
		if (Listeners[i].bNoHitTest) continue;

		// Prune dead entries in-place rather than requiring explicit unregistration on removal.
		if (Listeners[i].Panel != none && Listeners[i].Panel.bIsRemoved) {
			Listeners.Remove(i, 1);
			continue;
		}

		// Filter by key - '' entries respond to any key.
		if (Listeners[i].Key != '' && Listeners[i].Key != Key) continue;

		// Skip panels not ready for Flash access - reading MCPath on an uninited or
		// invisible panel returns garbage values and can produce false positives.
		if (!Listeners[i].Panel.bIsInited || !Listeners[i].Panel.bIsVisible) continue;

		// _xmouse/_ymouse give cursor position in the panel's local Flash coordinate space,
		// which is what we want for bounds comparison.
		MouseX = Movie.GetVariableNumber(Listeners[i].Panel.MCPath $ "._xmouse");
		MouseY = Movie.GetVariableNumber(Listeners[i].Panel.MCPath $ "._ymouse");

		GetHoverBounds(Listeners[i].Panel, Left, Right, Top, Bottom);

		if (MouseX >= Left && MouseY >= Top && MouseX <= Right && MouseY <= Bottom)
			return Listeners[i].Panel;
	}

	return none;
}

function GetHoverBounds(UIPanel Panel, out float Left, out float Right, out float Top, out float Bottom) {
	local int W, H;

	GetPanelDimensions(Panel, W, H);

	if (UIIcon(Panel) != none || UIText(Panel) != none) {
		// Flash reports _xmouse/_ymouse relative to the MC origin, but textWidth/textHeight
		// and ClassIconWidth/ClassIconHeight are anchored slightly right and down of that origin.
		// These multipliers empirically correct for that offset so the hit zone aligns
		// with the visible text/icon area rather than its container MC.
		Left   = W * 0.156; // values taken from SMTASJ testing
		Right  = W * 1.25;
		Top    = H * 0.0625;
		Bottom = H * 1.156;
	} else {
		Left   = 0;
		Right  = W;
		Top    = 0;
		Bottom = H;
	}
}

function GetPanelDimensions(UIPanel Panel, out int W, out int H) {
	// Guard against Flash access on destroyed or uninited panels - would throw Flash errors.
	if (Panel == none || Panel.bIsRemoved || !Panel.bIsInited) return;

	// UIIcon and UIText report their visual dimensions via Flash vars, not Panel.Width/Height,
	// because those are not set by the AS pipeline for these types.
	else if (UIIcon(Panel) != none) {
		W = Movie.GetVariableNumber(Panel.MCPath $ ".iconWidth");
		H = Movie.GetVariableNumber(Panel.MCPath $ ".iconHeight");
	}
	else if (UIText(Panel) != none) {
		W = Movie.GetVariableNumber(Panel.MCPath $ ".text.textWidth");
		H = Movie.GetVariableNumber(Panel.MCPath $ ".text.textHeight");
	}
	else {
		W = Movie.GetVariableNumber(Panel.MCPath $ "._width");
		H = Movie.GetVariableNumber(Panel.MCPath $ "._height");
	}
}

// ==========================================================================================
// LISTENER DISPATCH
// ==========================================================================================

function bool FireListenerFn(UIPanel Panel, name Key, EInputEvent Event) {
    local int                  i;
    local delegate<ListenerFn> Fn;
    local bool                 bReleaseMatch;

	bReleaseMatch = (Event == IE_Released && Panel == GetPressedPanel(Key));
	
	// A panel can have multiple registrations for different keys - fire all that match.
	for (i = 0; i < Listeners.Length; i++) {
        if (Listeners[i].bNoHitTest)                           continue;
        if (Listeners[i].Panel != Panel)                       continue;
        if (Listeners[i].Key != '' && Listeners[i].Key != Key) continue;
        Fn = Listeners[i].OnFired;
        if (Fn != none && Fn(Panel, Key, Event, bReleaseMatch, Listeners[i].Metadata)) return true; // consume it
    }
    return false;
}


// ==========================================================================================
// DEFAULT PROPERTIES
// ==========================================================================================

defaultproperties
{
	bAnimateOnInit = false
}