// health_target.cpp — tiny test program for the AI Cheat Engine.
// Player health lives in a heap struct, reached through TWO known pointer
// chains: g_player -> Player (health at +0x10) and
// g_world -> World -> Player (health at +0x20 -> +0x10).
// The heap addresses change on every run (ASLR), so a pointer chain found
// in one run must still resolve after the target restarts.
// It also carries one known value of each extra value type for the v1.3.0
// type tests: a float (100.5f), a double (12345.6789), a byte (0xAB) and a
// distinctive ASCII string ("CheatEngineTestPlayer").
// Build: cl.exe /EHsc /O2 health_target.cpp
#include <windows.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <string>
#include <thread>

struct Player {
    int pad0 = 0, pad1 = 0, pad2 = 0, pad3 = 0;
    int health = 100;   // offset 0x10
    int ammo = 30;      // offset 0x14
    float posX = 12.5f; // offset 0x18
    float posY = -3.25f;// offset 0x1C
    float posZ = 100.0f;// offset 0x20
    int pad4 = 0, pad5 = 0, pad6 = 0;  // offsets 0x24, 0x28, 0x2C
    char name[32] = "CheatEngineTestPlayer";  // offset 0x30
};

struct World {
    int wpad[8] = {0, 0, 0, 0, 0, 0, 0, 0};
    Player* player = nullptr;  // offset 0x20
};

// ---------- simulated Unreal layout (v1.7.0) ----------
// UObject header: vtable 0x00, flags 0x08, index 0x0C, class 0x10,
// FName (index + number) 0x18, outer 0x20 — 0x28 bytes total.
struct UEObjectHeader {
    void* vtable = nullptr;
    uint32_t flags = 0;
    uint32_t index = 0;
    void* classPrivate = nullptr;
    int32_t nameIndex = -1;
    int32_t nameNumber = 0;
    void* outer = nullptr;
};
static_assert(sizeof(UEObjectHeader) == 0x28,
              "UEObjectHeader must be 0x28");

struct SimGameInstance;
struct SimLocalPlayer;
struct SimPlayerController;
struct SimPawn;

struct SimWorld {
    UEObjectHeader header;
    char pad[0x1B8 - 0x28];
    SimGameInstance* owningGameInstance = nullptr;  // offset 0x1B8
};
struct SimGameInstance {
    UEObjectHeader header;
    char pad[0x38 - 0x28];
    SimLocalPlayer** localPlayers = nullptr;  // TArray data at 0x38
    uint32_t localPlayersCount = 0;           // 0x40
    uint32_t localPlayersMax = 0;             // 0x44
};
struct SimLocalPlayer {
    UEObjectHeader header;
    char pad[0x30 - 0x28];
    SimPlayerController* playerController = nullptr;  // offset 0x30
};
struct SimPlayerController {
    UEObjectHeader header;
    char pad[0x2A0 - 0x28];
    SimPawn* acknowledgedPawn = nullptr;  // offset 0x2A0
};
struct SimPawn {
    UEObjectHeader header;
    Player player;  // embedded at +0x28; health at pawn+0x38
};

static const char* kSimNames[] = {
    "SimWorld", "SimGameInstance", "SimLocalPlayer",
    "SimPlayerController", "SimPawn", "Player",
};
// Name-table anchor: the 8 bytes "UE_NAMES" followed immediately by the
// pointer to the name array. me_ue_object_name locates the table through
// this marker; real UE games use the FNamePool instead (future step).
struct NameTableAnchor {
    char marker[8];
    const char** names;
};
static NameTableAnchor g_nameAnchor = {{'U', 'E', '_', 'N', 'A', 'M', 'E',
                                        'S'},
                                       kSimNames};

// GWorld signature (UE4 pattern 1): mov rax, [rip+rel32];
// mov rcx, [rax+0x1B8]. The rel32 is filled in at startup — it points at
// g_worldPtr and is ASLR-independent (both ends move together).
static unsigned char kGWorldSig[14] = {
    0x48, 0x8B, 0x05, 0, 0, 0, 0,  // mov rax, [rip+rel32]
    0x48, 0x8B, 0x88, 0xB8, 0x01, 0x00, 0x00  // mov rcx, [rax+0x1B8]
};
SimWorld* g_worldPtr = nullptr;  // the pointer the signature resolves to

Player* g_player = nullptr;
World* g_world = nullptr;

// A small known function that writes to health — the v1.4.0 what-writes
// test watches the health address, sends "damage N", and checks the
// reported writer falls inside this function. noinline so the compiler
// keeps it as its own function with its own address.
__declspec(noinline) void takeDamage(int amount) {
    g_player->health -= amount;
}

// One known value per extra type. 100.5f and 42.5f are exactly
// representable in binary, so a float scan for them is exact.
float g_floatHealth = 100.5f;
double g_doubleValue = 12345.6789;
unsigned char g_byteValue = 0xAB;
char g_playerName[64] = "CheatEngineTestPlayer";

// Known byte signatures for AOB-scan testing. Three 12-byte arrays that
// differ in one byte (index 4) and are otherwise identical, so:
//   exact pattern "DE AD BE EF 01 11 22 33 44 55 66 77" matches kSigA only,
//   wildcard pattern "DE AD BE EF ?? 11 22 33 44 55 66 77" matches all three,
//   pattern "... FF ..." matches none.
// Distinctive enough (11 fixed bytes) that they occur nowhere else.
static const unsigned char kSigA[12] = {0xDE, 0xAD, 0xBE, 0xEF, 0x01,
                                        0x11, 0x22, 0x33, 0x44, 0x55,
                                        0x66, 0x77};
static const unsigned char kSigB[12] = {0xDE, 0xAD, 0xBE, 0xEF, 0x02,
                                        0x11, 0x22, 0x33, 0x44, 0x55,
                                        0x66, 0x77};
static const unsigned char kSigC[12] = {0xDE, 0xAD, 0xBE, 0xEF, 0x03,
                                        0x11, 0x22, 0x33, 0x44, 0x55,
                                        0x66, 0x77};

static void stdinThread() {
    std::string line;
    while (std::getline(std::cin, line)) {
        if (line.rfind("set ", 0) == 0) {
            g_player->health = atoi(line.c_str() + 4);
            printf("health set to %d\n", g_player->health);
            fflush(stdout);
        } else if (line.rfind("setfloat ", 0) == 0) {
            g_floatHealth = (float)atof(line.c_str() + 9);
            printf("float set to %f\n", (double)g_floatHealth);
            fflush(stdout);
        } else if (line.rfind("setdouble ", 0) == 0) {
            g_doubleValue = atof(line.c_str() + 10);
            printf("double set to %f\n", g_doubleValue);
            fflush(stdout);
        } else if (line.rfind("setbyte ", 0) == 0) {
            g_byteValue = (unsigned char)atoi(line.c_str() + 8);
            printf("byte set to %d\n", (int)g_byteValue);
            fflush(stdout);
        } else if (line.rfind("setname ", 0) == 0) {
            strncpy(g_playerName, line.c_str() + 8,
                    sizeof(g_playerName) - 1);
            g_playerName[sizeof(g_playerName) - 1] = '\0';
            printf("name set to %s\n", g_playerName);
            fflush(stdout);
        } else if (line.rfind("damage ", 0) == 0) {
            int amount = atoi(line.c_str() + 7);
            takeDamage(amount);
            printf("damaged by %d, health now %d\n", amount,
                   g_player->health);
            fflush(stdout);
        } else if (line == "quit") {
            printf("quitting\n");
            fflush(stdout);
            ExitProcess(0);
        }
    }
}

int main(int argc, char** argv) {
    // Build the simulated Unreal chain on the heap:
    // World -> GameInstance -> LocalPlayer -> PlayerController -> Pawn.
    // The pawn's embedded Player is THE player every other test uses
    // (health at pawn+0x38 == PLAYER+0x10).
    SimPawn* pawn = new SimPawn();
    SimPlayerController* controller = new SimPlayerController();
    SimLocalPlayer* localPlayer = new SimLocalPlayer();
    SimGameInstance* gameInstance = new SimGameInstance();
    SimWorld* simWorld = new SimWorld();
    simWorld->header.nameIndex = 0;
    gameInstance->header.nameIndex = 1;
    localPlayer->header.nameIndex = 2;
    controller->header.nameIndex = 3;
    pawn->header.nameIndex = 4;
    controller->acknowledgedPawn = pawn;
    localPlayer->playerController = controller;
    gameInstance->localPlayers = new SimLocalPlayer*[1]{localPlayer};
    gameInstance->localPlayersCount = 1;
    gameInstance->localPlayersMax = 1;
    simWorld->owningGameInstance = gameInstance;
    g_worldPtr = simWorld;
    // Fill in the GWorld signature's rel32: points at g_worldPtr.
    int32_t rel = (int32_t)((uint64_t)&g_worldPtr -
                            ((uint64_t)kGWorldSig + 7));
    memcpy(&kGWorldSig[3], &rel, 4);
    // The checksum read forces the compiler to keep the rel32 write —
    // the signature bytes are only ever read by the engine, not here.
    int sigSum = 0;
    for (int i = 0; i < 14; i++) sigSum += kGWorldSig[i];

    // Unity modes: load a test runtime DLL (built by build-engine170.bat)
    // so detection + the export-table reader have a real DLL to work on.
    // "unity" -> GameAssembly.dll (IL2CPP), "mono" -> mono.dll (Mono).
    HMODULE unityMod = nullptr;
    if (argc > 1 && strcmp(argv[1], "unity") == 0) {
        unityMod = LoadLibraryA("GameAssembly.dll");
    } else if (argc > 1 && strcmp(argv[1], "mono") == 0) {
        unityMod = LoadLibraryA("mono.dll");
    }

    Player* player = &pawn->player;
    World* world = new World();
    world->player = player;
    g_player = player;
    g_world = world;
    printf("HEALTH_TARGET PID=%lu\n", (unsigned long)GetCurrentProcessId());
    printf("PLAYER=0x%llX WORLD=0x%llX G_PLAYER=0x%llX G_WORLD=0x%llX\n",
           (unsigned long long)player, (unsigned long long)world,
           (unsigned long long)&g_player, (unsigned long long)&g_world);
    printf("UEWORLD=0x%llX PAWN=0x%llX CONTROLLER=0x%llX "
           "LOCALPLAYER=0x%llX GAMEINSTANCE=0x%llX\n",
           (unsigned long long)simWorld, (unsigned long long)pawn,
           (unsigned long long)controller, (unsigned long long)localPlayer,
           (unsigned long long)gameInstance);
    printf("GWORLDSIG=0x%llX GWORLDPTR=0x%llX NAMES=0x%llX SIGSUM=%d\n",
           (unsigned long long)kGWorldSig, (unsigned long long)&g_worldPtr,
           (unsigned long long)&g_nameAnchor, sigSum);
    if (unityMod != nullptr) {
        printf("UNITY=0x%llX\n", (unsigned long long)unityMod);
    }
    printf("SIGA=0x%llX SIGB=0x%llX SIGC=0x%llX\n",
           (unsigned long long)kSigA, (unsigned long long)kSigB,
           (unsigned long long)kSigC);
    printf("FLOAT=0x%llX DOUBLE=0x%llX BYTE=0x%llX NAME=0x%llX\n",
           (unsigned long long)&g_floatHealth,
           (unsigned long long)&g_doubleValue,
           (unsigned long long)&g_byteValue,
           (unsigned long long)g_playerName);
    printf("DAMAGE=0x%llX\n", (unsigned long long)&takeDamage);
    printf("STRUCTNAME=0x%llX\n", (unsigned long long)player->name);
    fflush(stdout);
    std::thread(stdinThread).detach();
    int tick = 0;
    while (true) {
        printf("health=%d\n", g_player->health);
        fflush(stdout);
        Sleep(1000);
        tick++;
        if (tick % 5 == 0 && g_player->health > 10) g_player->health -= 1;
        if (tick % 30 == 0) g_player->health += 25;
    }
    return 0;
}
