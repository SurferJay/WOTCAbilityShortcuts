// Utils.uc
class Utils extends Object abstract config(F1SSJNullConfig);

var config(NullConfig) array<name> IsModActiveCheckedNames; //cached array of mods checked names
var config(NullConfig) array<bool> IsModActiveCheckedBools; //cached array of mods checked results
var config(NullConfig) bool        bHasModWOTCLootIndicator_Extended, bHasModWOTCLootIndicator, bHasModTacticalStatOverhaul, bHasModShowHealthValuesWOTC,
                                   bHasModNumericHealthDisplayWotC, bHasVanilla, bHasGotchaAgainRedux, bHasSMTASJGARBridge;

static final function bool IsModActive(name ModName) {
	local XComOnlineEventMgr EventManager;
    local int                CacheIndex, Index;
	local bool               bIsActive;

	// Check cache first
    CacheIndex = default.IsModActiveCheckedNames.Find(ModName);
    if (CacheIndex != INDEX_NONE) return default.IsModActiveCheckedBools[CacheIndex];

	EventManager = `ONLINEEVENTMGR;
	for (Index = EventManager.GetNumDLC() - 1; Index >= 0; Index--)
		if (EventManager.GetDLCNames(Index) == ModName) {
			bIsActive = true; break;
		}
		
    default.IsModActiveCheckedNames.AddItem(ModName);
    default.IsModActiveCheckedBools.AddItem(bIsActive);
	return bIsActive;
}

static final function InitModActiveBools() {
	default.bHasModWOTCLootIndicator_Extended = `Utils.IsModActive('WOTCLootIndicator_Extended');
	default.bHasModWOTCLootIndicator          = `Utils.IsModActive('WOTCLootIndicator'         );
	default.bHasModTacticalStatOverhaul       = `Utils.IsModActive('TacticalStatOverhaul'      );
	default.bHasModShowHealthValuesWOTC       = `Utils.IsModActive('ShowHealthValuesWOTC'      );
	default.bHasModNumericHealthDisplayWotC   = `Utils.IsModActive('NumericHealthDisplayWotC'  );
	default.bHasGotchaAgainRedux              = `Utils.IsModActive('WOTC_GotchaAgainRedux'     );
	default.bHasSMTASJGARBridge               = `Utils.IsModActive('WOTCShowMeTheAPGARBridge'  );
	default.bHasVanilla = !default.bHasModWOTCLootIndicator_Extended && !default.bHasModWOTCLootIndicator && !default.bHasModTacticalStatOverhaul
		&& !default.bHasModShowHealthValuesWOTC && !default.bHasModNumericHealthDisplayWotC;
}

static final function bool HasModWOTCLootIndicator_Extended() {return default.bHasModWOTCLootIndicator_Extended;}
static final function bool HasModWOTCLootIndicator         () {return default.bHasModWOTCLootIndicator         ;}
static final function bool HasModTacticalStatOverhaul      () {return default.bHasModTacticalStatOverhaul      ;}
static final function bool HasModShowHealthValuesWOTC      () {return default.bHasModShowHealthValuesWOTC      ;}
static final function bool HasModNumericHealthDisplayWotC  () {return default.bHasModNumericHealthDisplayWotC  ;}
static final function bool HasVanilla                      () {return default.bHasVanilla                      ;}
static final function bool HasGotchaAgainRedux             () {return default.bHasGotchaAgainRedux             ;}
static final function bool HasSMTASJGARBridge              () {return default.bHasSMTASJGARBridge              ;}

static final function SubmitOrCleanupGameState(XComGameState GameState, optional bool bForceCleanup) {
	if      (GameState == none)                                        return;
	else if (bForceCleanup || gameState.GetNumGameStateObjects() <= 0) `XCOMHISTORY.CleanupPendingGameState(GameState);
	else if (`GAMERULES != none)                                       `GAMERULES.SubmitGameState(GameState);
	else                                                               `XCOMHISTORY.AddGameStateToHistory(GameState);
}

static function Log(string message) {
	`log(message,,'WOTCAbilityShortcuts');
}