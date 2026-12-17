#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <dhooks>

#define PLUGIN_VERSION "1.0.0"

public Plugin myinfo =
{
	name = "FixScriptOverlayShaders",
	author = "Rushaway",
	description = "Clears VScript screen overlays whose shader ships in the map (white screen on CS:S 11345315+ clients)",
	version = PLUGIN_VERSION,
	url = "https://github.com/srcdslab/sm-plugin-FixScriptOverlayShaders"
};

#define GAMEDATA_FILE   "FixScriptOverlayShaders.games"
#define OVERLAY_PROP    "m_szScriptOverlayMaterial"

// A .vmt is a few hundred bytes; anything bigger is not a material we can judge
#define MAX_VMT_SIZE    16384
// "patch" materials can include other patch materials
#define MAX_PATCH_DEPTH 4

// Material name (as the map passed it) -> true when its shader ships in the map.
// Reset on every map start: another map can ship another material under the same name.
StringMap g_smVerdicts;

public void OnPluginStart()
{
	GameData gd = new GameData(GAMEDATA_FILE);
	if (gd == null)
		SetFailState("Failed to load gamedata %s", GAMEDATA_FILE);

	EnableDetour(gd, "CBasePlayer::SetScriptOverlayMaterial", Detour_SetScriptOverlayMaterial_Post);
	EnableDetour(gd, "CBasePlayer::InputSetScriptOverlayMaterial", Detour_InputSetScriptOverlayMaterial_Post);

	delete gd;

	g_smVerdicts = new StringMap();
}

void EnableDetour(GameData gd, const char[] sName, DHookCallback fnCallback)
{
	DynamicDetour hDetour = DynamicDetour.FromConf(gd, sName);
	if (hDetour == null)
		SetFailState("Failed to set up the detour of %s", sName);

	if (!hDetour.Enable(Hook_Post, fnCallback))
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
		LogMessage("Clearing script overlay \"%s\": its shader \"%s\" ships in the map and CS:S clients no longer load map shaders (white screen).", sMaterial, sShader);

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
