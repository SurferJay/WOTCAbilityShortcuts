// XComGameState_ASSJ_Toggle.uc
class XComGameState_ASSJ_Toggle extends XComGameState_BaseObject;

var int ToggleState; // 0 = disabled, 1 = enabled

static final function SetToggle(int newState, optional XComGameState GameState, optional bool bIsReset) {
	local int                       GetResult;
	local bool                      bWasCreated;
	local XComGameState_ASSJ_Toggle Toggle;
	local XComGameState             NewGameState;

	GetResult = GetOrCreateToggle(Toggle, GameState);
	if (GetResult == -1) return;
	
	// Skip if toggle already set. Skip reset if it exists and is persisting.
	bWasCreated = GetResult == 1;
	if (Toggle.ToggleState == newState || (bIsReset && !bWasCreated && class'ASSJ_ShortcutContainerManager'.default.bTogglePersists)) return;

	// Set toggle to new state
	NewGameState = (GameState != none) ? GameState : class'XComGameStateContext_ChangeContainer'.static.CreateChangeState("Adding WOTC_ManualReveal Squad Toggle");
	Toggle = XComGameState_ASSJ_Toggle(NewGameState.ModifyStateObject(class'XComGameState_ASSJ_Toggle', Toggle.ObjectID));
	Toggle.ToggleState = newState;
	if (GameState == none) `Utils.SubmitOrCleanupGameState(NewGameState);
}

// Gets (from gamestate or history) or creates a new toggle gamestate on command (returns: -1=error, 0=Existing, 1=New)
static final function int GetOrCreateToggle(optional out XComGameState_ASSJ_Toggle outToggle, optional XComGameState GameState) {
	if (GameState != none) foreach GameState.IterateByClassType(class'XComGameState_ASSJ_Toggle', outToggle) break;                                      // try from gamestate
	if (outToggle == none) outToggle = XComGameState_ASSJ_Toggle(`XCOMHISTORY.GetSingleGameStateObjectForClass(class'XComGameState_ASSJ_Toggle', true)); // try from history
	if (outToggle == none) {outToggle = CreateToggle(GameState); return 1;} //  1 = new gamestate
	return OutToggle == none ? -1 : 0;                                      // -1 = error, 0 = existing gamestate
}

// Creates a new toggle gamestate on command. TIP: Pass the pending gamestate if it exists. ex: StartState if using from InstallNewCampaign
static final private function XComGameState_ASSJ_Toggle CreateToggle(optional XComGameState GameState) {
	local XComGameState             NewGameState;
	local XComGameState_ASSJ_Toggle Toggle;

	NewGameState = (GameState != none) ? GameState : class'XComGameStateContext_ChangeContainer'.static.CreateChangeState("Adding WOTC_ManualReveal Squad Toggle");
	Toggle = XComGameState_ASSJ_Toggle(NewGameState.CreateNewStateObject(class'XComGameState_ASSJ_Toggle'));
	Toggle.ToggleState = class'ASSJ_ShortcutContainerManager'.default.bDefaultToggleOn ? 1 : 0;
	if (GameState == none) `Utils.SubmitOrCleanupGameState(NewGameState); // only submit if no gamestate was provided
	return Toggle;
}