#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <dhooks>

#define PLUGIN_VERSION "1.0.2"

public Plugin myinfo =
{
	name = "FixScriptOverlayShaders",
	author = "Rushaway",
	description = "Clears screen overlays whose shader ships in the map (white screen on CS:S 11345315+ clients)",
	version = PLUGIN_VERSION,
	url = "https://github.com/srcdslab/sm-plugin-FixScriptOverlayShaders"
};

#define GAMEDATA_FILE   "FixScriptOverlayShaders.games"
#define OVERLAY_PROP    "m_szScriptOverlayMaterial"
// One datamap field per overlay: "m_iszOverlayNames[0]" ... "m_iszOverlayNames[9]" (keys OverlayName1..10)
#define ENV_OVERLAY_PROP "m_iszOverlayNames[%d]"
#define MAX_SCREEN_OVERLAYS 10

// fieldtype_t (datamap.h)
#define FIELD_STRING    2

// point_clientcommand lines we rewrite: up to MAX_COMMANDS commands of MAX_COMMAND_LEN bytes each.
// SourceMod's ClientCommand formats into a 254-byte buffer, so each command is sent on its own;
// a line with a longer command or more commands is left to the engine untouched.
#define MAX_LINE_LEN    1024
#define MAX_COMMAND_LEN 254
#define MAX_COMMANDS    16

// A .vmt is a few hundred bytes; anything bigger is not a material we can judge
#define MAX_VMT_SIZE    16384
// "patch" materials can include other patch materials
#define MAX_PATCH_DEPTH 4

// Material name (as the map passed it) -> true when its shader ships in the map.
// Reset on every map start: another map can ship another material under the same name.
StringMap g_smVerdicts;

// inputdata_t layout (from the gamedata)
int g_iInputActivator;
int g_iInputValue;
int g_iInputFieldType;

public void OnPluginStart()
{
	GameData gd = new GameData(GAMEDATA_FILE);
	if (gd == null)
		SetFailState("Failed to load gamedata %s", GAMEDATA_FILE);

	EnableDetour(gd, "CBasePlayer::SetScriptOverlayMaterial", Detour_SetScriptOverlayMaterial_Post);
	EnableDetour(gd, "CBasePlayer::InputSetScriptOverlayMaterial", Detour_InputSetScriptOverlayMaterial_Post);

	g_iInputActivator = GetOffsetOrFail(gd, "inputdata_t::pActivator");
	g_iInputValue = GetOffsetOrFail(gd, "inputdata_t::value");
	g_iInputFieldType = GetOffsetOrFail(gd, "inputdata_t::value.fieldType");

	EnableDetour(gd, "CPointClientCommand::InputCommand", Detour_PointClientCommand_Pre, Hook_Pre);
	EnableDetour(gd, "CEnvScreenOverlay::InputStartOverlay", Detour_EnvScreenOverlay_Pre, Hook_Pre);
	EnableDetour(gd, "CEnvScreenOverlay::InputSwitchOverlay", Detour_EnvScreenOverlay_Pre, Hook_Pre);

	delete gd;

	g_smVerdicts = new StringMap();
}

int GetOffsetOrFail(GameData gd, const char[] sName)
{
	int iOffset = gd.GetOffset(sName);
	if (iOffset == -1)
		SetFailState("Failed to get offset %s", sName);
	return iOffset;
}

void EnableDetour(GameData gd, const char[] sName, DHookCallback fnCallback, HookMode iMode = Hook_Post)
{
	DynamicDetour hDetour = DynamicDetour.FromConf(gd, sName);
	if (hDetour == null)
		SetFailState("Failed to set up the detour of %s", sName);

	if (!hDetour.Enable(iMode, fnCallback))
		SetFailState("Failed to enable the detour of %s", sName);
}

// Also called right after OnPluginStart on a late load
public void OnMapStart()
{
	delete g_smVerdicts;
	g_smVerdicts = new StringMap();

	// Late load: clear the overlays already set (nobody is in game on a real map start)
	for (int iClient = 1; iClient <= MaxClients; iClient++)
	{
		if (IsClientInGame(iClient))
			CheckOverlay(iClient);
	}
}

// VScript CBasePlayer::SetScriptOverlayMaterial(string)
MRESReturn Detour_SetScriptOverlayMaterial_Post(int iEntity, DHookParam hParams)
{
	CheckOverlay(iEntity);
	return MRES_Ignored;
}

// Input "SetScriptOverlayMaterial" (the engine inlines SetScriptOverlayMaterial in it)
MRESReturn Detour_InputSetScriptOverlayMaterial_Post(int iEntity, DHookParam hParams)
{
	CheckOverlay(iEntity);
	return MRES_Ignored;
}

// point_clientcommand "Command": the map sends a console command to the activator, often
// "r_screenoverlay <material>". Rewrite the overlays whose shader ships in the map to
// "r_screenoverlay off" and send the commands ourselves; leave everything else to the engine.
MRESReturn Detour_PointClientCommand_Pre(int iEntity, DHookParam hParams)
{
	// Maps send the command line as a string; leave converted values (variant_t::ToString()) to the engine
	if (hParams.GetObjectVar(1, g_iInputFieldType, ObjectValueType_Int) != FIELD_STRING)
		return MRES_Ignored;

	char sCommand[MAX_LINE_LEN];
	hParams.GetObjectVarString(1, g_iInputValue, ObjectValueType_String, sCommand, sizeof(sCommand));
	if (!sCommand[0] || StrContains(sCommand, "r_screenoverlay", false) == -1)
		return MRES_Ignored;

	// Same target as the engine: player 1 in single player, else the activator if it is a player
	int iClient = MaxClients == 1 ? 1 : hParams.GetObjectVar(1, g_iInputActivator, ObjectValueType_CBaseEntityPtr);
	if (iClient < 1 || iClient > MaxClients || !IsClientInGame(iClient) || IsFakeClient(iClient))
		return MRES_Ignored;

	char sCommands[MAX_COMMANDS][MAX_COMMAND_LEN];
	int iCommands = SplitCommands(sCommand, sCommands, MAX_COMMANDS);
	if (iCommands <= 0)
		return MRES_Ignored;

	bool bChanged = false;
	for (int i = 0; i < iCommands; i++)
	{
		if (IsMapShaderOverlayCommand(sCommands[i]))
		{
			strcopy(sCommands[i], sizeof(sCommands[]), "r_screenoverlay off");
			bChanged = true;
		}
	}

	if (!bChanged)
		return MRES_Ignored;

	for (int i = 0; i < iCommands; i++)
	{
		if (sCommands[i][0])
			ClientCommand(iClient, "%s", sCommands[i]);
	}
	return MRES_Supercede;
}

// Splits a console line on ';' and new lines outside quotes, like the client's command buffer.
// Returns the number of commands, or -1 when the line does not fit (too many or too long commands).
int SplitCommands(const char[] sLine, char[][] sCommands, int iMax)
{
	int iCount = 0;
	int iLen = 0;
	bool bQuoted = false;
	for (int i = 0; ; i++)
	{
		char c = sLine[i];
		if (c == '"')
			bQuoted = !bQuoted;

		if (c == '\0' || (!bQuoted && (c == ';' || c == '\n' || c == '\r')))
		{
			if (iCount < iMax)
			{
				sCommands[iCount][iLen] = '\0';
				TrimString(sCommands[iCount]);
				if (sCommands[iCount][0])
					iCount++;
			}
			iLen = 0;
			if (c == '\0')
				break;
			continue;
		}

		if (iCount == iMax || iLen == MAX_COMMAND_LEN - 1)
			return -1;

		sCommands[iCount][iLen++] = c;
	}

	return iCount;
}

bool IsMapShaderOverlayCommand(const char[] sCommand)
{
	char sName[32];
	int iPos = BreakString(sCommand, sName, sizeof(sName));
	if (iPos == -1 || !StrEqual(sName, "r_screenoverlay", false))
		return false;

	char sMaterial[PLATFORM_MAX_PATH];
	BreakString(sCommand[iPos], sMaterial, sizeof(sMaterial));
	if (!sMaterial[0] || StrEqual(sMaterial, "off", false))
		return false;

	return IsMapShaderMaterial(sMaterial);
}

// env_screenoverlay "StartOverlays" / "SwitchOverlay": the client draws m_iszOverlayNames.
// Clear the names whose shader ships in the map before the entity starts them.
MRESReturn Detour_EnvScreenOverlay_Pre(int iEntity, DHookParam hParams)
{
	if (iEntity <= MaxClients || !IsValidEntity(iEntity))
		return MRES_Ignored;

	char sProp[32];
	char sMaterial[PLATFORM_MAX_PATH];
	bool bChanged = false;
	for (int i = 0; i < MAX_SCREEN_OVERLAYS; i++)
	{
		FormatEx(sProp, sizeof(sProp), ENV_OVERLAY_PROP, i);
		GetEntPropString(iEntity, Prop_Data, sProp, sMaterial, sizeof(sMaterial));
		if (sMaterial[0] && IsMapShaderMaterial(sMaterial))
		{
			SetEntPropString(iEntity, Prop_Data, sProp, "");
			bChanged = true;
		}
	}

	if (bChanged)
		ChangeEdictState(iEntity);

	return MRES_Ignored;
}

// Runs right after the overlay was written, in the same tick, before any snapshot leaves:
// the client never receives the material we clear.
void CheckOverlay(int iEntity)
{
	if (iEntity < 1 || iEntity > MaxClients || !IsValidEntity(iEntity))
		return;

	char sMaterial[PLATFORM_MAX_PATH];
	GetEntPropString(iEntity, Prop_Send, OVERLAY_PROP, sMaterial, sizeof(sMaterial));
	if (!sMaterial[0] || !IsMapShaderMaterial(sMaterial))
		return;

	SetEntPropString(iEntity, Prop_Send, OVERLAY_PROP, "");
}

bool IsMapShaderMaterial(const char[] sMaterial)
{
	bool bVerdict;
	if (g_smVerdicts.GetValue(sMaterial, bVerdict))
		return bVerdict;

	char sShader[PLATFORM_MAX_PATH];
	bVerdict = UsesMapShader(sMaterial, sShader, sizeof(sShader), 0);
	g_smVerdicts.SetValue(sMaterial, bVerdict);

	if (bVerdict)
		LogMessage("Clearing screen overlay \"%s\": its shader \"%s\" ships in the map and CS:S clients no longer load map shaders (white screen).", sMaterial, sShader);

	return bVerdict;
}

bool UsesMapShader(const char[] sMaterial, char[] sShader, int iShaderLen, int iDepth)
{
	if (iDepth > MAX_PATCH_DEPTH)
		return false;

	char sPath[PLATFORM_MAX_PATH];
	BuildMaterialPath(sMaterial, sPath, sizeof(sPath));

	// GAME includes the map's pakfile, where these materials live
	int iSize = FileSize(sPath, true, "GAME");
	if (iSize <= 0 || iSize >= MAX_VMT_SIZE)
		return false;

	File hFile = OpenFile(sPath, "rb", true, "GAME");
	if (hFile == null)
		return false;

	char[] sBuffer = new char[iSize + 1];
	int iRead = hFile.ReadString(sBuffer, iSize + 1, iSize);
	delete hFile;
	if (iRead <= 0)
		return false;

	KeyValues kv = new KeyValues("");
	if (!kv.ImportFromString(sBuffer, sPath))
	{
		delete kv;
		return false;
	}

	bool bResult = false;
	char sSection[64];
	kv.GetSectionName(sSection, sizeof(sSection));

	if (StrEqual(sSection, "patch", false))
	{
		char sInclude[PLATFORM_MAX_PATH];
		kv.GetString("include", sInclude, sizeof(sInclude));
		if (sInclude[0])
			bResult = UsesMapShader(sInclude, sShader, iShaderLen, iDepth + 1);
	}
	else
	{
		// screenspace_general (and its variants) take compiled shaders by name
		static const char sKeys[][] = { "$pixshader", "$vertexshader" };
		for (int i = 0; i < sizeof(sKeys) && !bResult; i++)
		{
			kv.GetString(sKeys[i], sShader, iShaderLen);
			if (sShader[0] && IsMapShader(sShader))
				bResult = true;
		}
	}

	delete kv;
	return bResult;
}

// "luffaren/foo", "luffaren/foo.vmt", "materials/luffaren/foo.vmt" -> "materials/luffaren/foo.vmt"
void BuildMaterialPath(const char[] sMaterial, char[] sPath, int iLen)
{
	char sName[PLATFORM_MAX_PATH];
	strcopy(sName, sizeof(sName), sMaterial);
	ReplaceString(sName, sizeof(sName), "\\", "/");

	int iStart = 0;
	if (StrContains(sName, "materials/", false) == 0)
		iStart = 10;

	int iNameLen = strlen(sName);
	if (iNameLen >= 4 && StrEqual(sName[iNameLen - 4], ".vmt", false))
		sName[iNameLen - 4] = '\0';

	FormatEx(sPath, iLen, "materials/%s.vmt", sName[iStart]);
}

// The client looks shaders up in shaders/fxc (and shaders/psh, shaders/vsh for old ones).
// Since build 11345315 it skips the map's pakfile, and .vcs files cannot be downloaded.
bool IsMapShader(const char[] sShader)
{
	if (IsMapShaderFile(sShader))
		return true;

	// screenspace_general loads "<name>_ps20b" instead of "<name>_ps20" on ps2.0b hardware (every
	// client today), so maps often name the _ps20 shader in the material and only ship the _ps20b file
	// (ze_lotr_middle_earth_b7, ze_megaman_v2_1, ze_timeshifter_a2)
	int iLen = strlen(sShader);
	if (iLen > 5 && StrEqual(sShader[iLen - 5], "_ps20", false))
	{
		char sShaderB[PLATFORM_MAX_PATH];
		FormatEx(sShaderB, sizeof(sShaderB), "%sb", sShader);
		return IsMapShaderFile(sShaderB);
	}
	return false;
}

bool IsMapShaderFile(const char[] sShader)
{
	static const char sDirs[][] = { "fxc", "psh", "vsh" };
	char sPath[PLATFORM_MAX_PATH];
	for (int i = 0; i < sizeof(sDirs); i++)
	{
		FormatEx(sPath, sizeof(sPath), "shaders/%s/%s.vcs", sDirs[i], sShader);
		if (FileExists(sPath, true, "BSP"))
			return true;
	}
	return false;
}
