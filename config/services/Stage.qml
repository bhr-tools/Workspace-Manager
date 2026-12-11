pragma Singleton

import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import QtQuick

// Per-workspace stage manager. On an enabled workspace a single tiled window
// stays on stage; the others wait backstage in a hidden special workspace
// (special:stage-<id>) and are listed in the strip. Backstage windows float at
// exactly the stage window's size, so a swap never resizes anything: apps
// would otherwise show a half-drawn frame while they catch up. Hyprland
// remains the source of truth: only the set of enabled workspaces is stored on
// disk.
Singleton {
    id: root

    property var enabled: []
    property bool loaded: false
    // Stage window of each enabled workspace at the last reconcile (id → address).
    property var staged: ({})

    readonly property string prefix: "stage-"
    readonly property string stateDir: (Quickshell.env("XDG_STATE_HOME") || Quickshell.env("HOME") + "/.local/state") + "/workspace-manager"


    // --- Queries ---

    function specialName(ws: int): string {
        return "special:" + prefix + ws;
    }

    // Workspace id whose backstage is `workspaceName`, or -1.
    function stageOf(workspaceName: string): int {
        const head = "special:" + prefix;
        return workspaceName.startsWith(head) ? parseInt(workspaceName.slice(head.length)) : -1;
    }

    function isEnabled(ws: int): bool {
        return enabled.includes(ws);
    }

    // Tiled windows on the workspace itself; floating ones (dialogs, pickers) are left alone.
    function onStage(ws: int): var {
        return Hypr.clients.filter(c => c.workspace.id === ws && !c.floating && !c.pinned);
    }

    // Backstage windows, most recently used first.
    function stripOf(ws: int): var {
        const name = specialName(ws);
        return Hypr.clients.filter(c => c.workspace.name === name)
            .sort((a, b) => a.focusHistoryID - b.focusHistoryID);
    }

    function focusedWorkspace(): int {
        return Hyprland.focusedWorkspace?.id ?? Hypr.focusedMonitor?.activeWorkspace?.id ?? -1;
    }


    // --- Actions ---

    function toggle(ws: int): void {
        if (ws <= 0)
            return;
        if (isEnabled(ws)) {
            enabled = enabled.filter(w => w !== ws);
            const strip = stripOf(ws);
            run([
                ...bringBack(ws, strip.map(c => c.address)),
                ...animate([...onStage(ws), ...strip].map(c => c.address), true),
            ]);
        } else {
            enabled = [...enabled, ws];
            reconcile();
        }
        save();
    }

    // Focuses a window; a backstage one is put on stage first.
    function show(address: string): void {
        const ws = stageOf(Hypr.clientMap[address]?.workspace.name ?? "");
        run(ws < 0 ? [`focuswindow address:${address}`] : promote(ws, address));
    }

    function cycle(recent: bool): void {
        const ws = focusedWorkspace();
        const strip = isEnabled(ws) ? stripOf(ws) : [];
        if (strip.length > 0)
            show((recent ? strip[0] : strip[strip.length - 1]).address);
    }

    // Moves windows to a workspace; on a stage workspace they land backstage.
    function sendTo(addresses: var, ws: int): void {
        const target = isEnabled(ws) ? specialName(ws) : String(ws);
        const commands = addresses
            .filter(a => {
                const c = Hypr.clientMap[a];
                return c && c.workspace.id !== ws && c.workspace.name !== target;
            })
            .reduce((commands, a) => commands.concat(
                animate([a], !isEnabled(ws)),
                !isEnabled(ws) && stageOf(Hypr.clientMap[a].workspace.name) > 0
                    ? bringBack(ws, [a])
                    : [`movetoworkspacesilent ${target},address:${a}`]), []);
        run(commands);
    }

    // Moves every window of `src` to `dst`, which takes over src's mode, and
    // lets `src` close. On a target without tiled windows the layout is replayed
    // split by split, so the windows keep their places; `pointer` is where the
    // cursor goes back afterwards.
    function merge(src: int, dst: int, pointer: point): void {
        if (src <= 0 || dst <= 0 || src === dst)
            return;
        const stage = isEnabled(src);
        const windows = Hypr.clients.filter(c => c.workspace.id === src);
        const tiled = windows.filter(c => !c.floating);
        const strip = stage ? stripOf(src) : [];
        const commands = [];

        // The target adopts the source's mode. On stage, the source's window
        // takes the stage and the target's step back; off stage, the target's
        // backstage comes back.
        const behind = isEnabled(dst) ? stripOf(dst) : [];
        if (stage && tiled.length > 0) {
            const staged = onStage(dst);
            commands.push(...animate(staged.map(c => c.address), false));
            commands.push(...staged.map(c => `movetoworkspacesilent ${specialName(dst)},address:${c.address}`));
        } else if (!stage && behind.length > 0) {
            commands.push(...bringBack(dst, behind.map(c => c.address)));
            commands.push(...animate([...onStage(dst), ...behind].map(c => c.address), true));
        }
        enabled = [...enabled.filter(w => w !== src && w !== dst), ...(stage ? [dst] : [])];
        save();

        commands.push(...animate([...windows, ...strip].map(c => c.address), !stage));

        // Geometry is kept relative to the screen the windows come from.
        const from = Hypr.monitorMap[Hypr.workspaces.find(w => w.id === src)?.monitor];
        const to = Hypr.monitorMap[Hypr.workspaces.find(w => w.id === dst)?.monitor] ?? from;
        const dx = (to?.x ?? 0) - (from?.x ?? 0);
        const dy = (to?.y ?? 0) - (from?.y ?? 0);

        const empty = stage || !Hypr.clients.some(c => c.workspace.id === dst && !c.floating);
        const tree = empty ? splitTree(tiled) : null;
        if (tree) {
            commands.push(...replay(tree, dst, dx, dy));
            commands.push(...tiled.map(c => `resizewindowpixel exact ${c.size[0]} ${c.size[1]},address:${c.address}`));
        } else {
            commands.push(...tiled
                .sort((a, b) => a.at[0] - b.at[0] || a.at[1] - b.at[1])
                .map(c => `movetoworkspacesilent ${dst},address:${c.address}`));
        }
        for (const c of windows.filter(c => c.floating))
            commands.push(
                `movetoworkspacesilent ${dst},address:${c.address}`,
                `movewindowpixel exact ${c.at[0] + dx} ${c.at[1] + dy},address:${c.address}`,
                `resizewindowpixel exact ${c.size[0]} ${c.size[1]},address:${c.address}`);
        commands.push(...strip.map(c => `movetoworkspacesilent ${specialName(dst)},address:${c.address}`));

        // A displayed workspace never closes: its screen switches to the target
        // if it is there, or to another of its workspaces.
        const shown = Hypr.monitors.find(m => m.activeWorkspace.id === src);
        if (shown) {
            const others = Hypr.workspaces
                .filter(w => w.id > 0 && w.id !== src && w.monitor === shown.name)
                .map(w => w.id)
                .sort((a, b) => a - b);
            const next = others.includes(dst) ? dst : others[0];
            if (next !== undefined) {
                commands.push(`focusmonitor ${shown.name}`, `workspace ${next}`);
                if (!shown.focused)
                    commands.push(`focusmonitor ${Hypr.focusedMonitor.name}`);
            }
        }
        if (tree || shown)
            commands.push(`movecursor ${Math.round(pointer.x)} ${Math.round(pointer.y)}`);
        run(commands);
    }

    // The tiled windows as a tree of guillotine cuts ({ client } leaves,
    // { first, second } splits, each with its bounding box), or null when they
    // cannot be cut that way.
    function splitTree(clients: var): var {
        if (clients.length === 0)
            return null;
        // QML's JS engine cannot spread an array into Math.min.
        const box = clients.reduce((b, c) => ({
            x: Math.min(b.x, c.at[0]),
            y: Math.min(b.y, c.at[1]),
            right: Math.max(b.right, c.at[0] + c.size[0]),
            bottom: Math.max(b.bottom, c.at[1] + c.size[1]),
        }), { x: Infinity, y: Infinity, right: -Infinity, bottom: -Infinity });
        if (clients.length === 1)
            return { client: clients[0], box: box };
        for (const axis of [0, 1]) {
            for (const cut of clients.map(c => c.at[axis] + c.size[axis])) {
                const first = clients.filter(c => c.at[axis] + c.size[axis] <= cut);
                const second = clients.filter(c => c.at[axis] >= cut);
                if (first.length === 0 || second.length === 0 || first.length + second.length !== clients.length)
                    continue;
                const a = splitTree(first);
                const b = splitTree(second);
                return a && b ? { first: a, second: b, box: box } : null;
            }
        }
        return null;
    }

    // Moves a tree's windows in so that each one splits the window holding its
    // region, the cursor placed where it should land: dwindle opens on the
    // window under the cursor, on the cursor's side.
    function replay(tree: var, ws: int, dx: int, dy: int): var {
        const lead = node => node.client ?? lead(node.first);
        const commands = [`movetoworkspacesilent ${ws},address:${lead(tree).address}`];
        const walk = node => {
            if (node.client)
                return;
            const b = node.second.box;
            commands.push(
                `movecursor ${Math.round((b.x + b.right) / 2) + dx} ${Math.round((b.y + b.bottom) / 2) + dy}`,
                `movetoworkspacesilent ${ws},address:${lead(node.second).address}`);
            walk(node.first);
            walk(node.second);
        };
        walk(tree);
        return commands;
    }

    function goTo(ws: int, monitorName: string): void {
        run([`focusmonitor ${monitorName}`, `workspace ${ws}`]);
    }

    // The window comes in floating, over the stage window, so the workspace is
    // never empty in between; it only tiles once that one has left, taking the
    // very place it already has. Focusing it first displays the workspace:
    // Hyprland tiles a window of a hidden workspace on the displayed one
    // instead. The window sent backstage is floated there by reconcile.
    function promote(ws: int, address: string): var {
        return [
            ...animate([address, ...onStage(ws).map(c => c.address)], false),
            `movetoworkspacesilent ${ws},address:${address}`,
            `focuswindow address:${address}`,
            ...onStage(ws).map(c => `movetoworkspacesilent ${specialName(ws)},address:${c.address}`),
            `settiled address:${address}`,
        ];
    }

    // Brings backstage windows back to a workspace as tiled windows. Tiling a
    // hidden window lands it on the displayed workspace, hence the move after.
    function bringBack(ws: int, addresses: var): var {
        return addresses.reduce((all, a) => all.concat(`settiled address:${a}`, `movetoworkspacesilent ${ws},address:${a}`), []);
    }

    // Floats backstage windows over the stage window's exact place.
    function fit(stage: var, strip: var): var {
        return strip
            .filter(c => !c.floating || c.at[0] !== stage.at[0] || c.at[1] !== stage.at[1]
                || c.size[0] !== stage.size[0] || c.size[1] !== stage.size[1])
            .reduce((all, c) => all.concat(
                c.floating ? [] : [`setfloating address:${c.address}`],
                `resizewindowpixel exact ${stage.size[0]} ${stage.size[1]},address:${c.address}`,
                `movewindowpixel exact ${stage.at[0]} ${stage.at[1]},address:${c.address}`), []);
    }

    // Windows of a stage workspace swap and resize without animation: Hyprland's
    // window curve overshoots, which makes every swap bounce.
    function animate(addresses: var, on: bool): var {
        return addresses.map(a => `setprop address:${a} no_anim ${on ? "unset" : "1"}`);
    }

    function run(commands: var): void {
        if (commands.length === 0)
            return;
        Hypr.batch(commands);
        // Let Hyprland apply the batch before judging its state again.
        settle.restart();
    }

    // Brings every enabled workspace back to "one tiled window on stage".
    function reconcile(): void {
        if (!loaded || settle.running)
            return;
        const commands = [];

        // A backstage was revealed (a switcher focused one of its windows):
        // hide it again and put that window on stage instead.
        for (const monitor of Hypr.monitors) {
            const ws = stageOf(monitor.specialWorkspace?.name ?? "");
            if (ws < 0)
                continue;
            if (!monitor.focused)
                commands.push(`focusmonitor ${monitor.name}`);
            commands.push(`togglespecialworkspace ${prefix}${ws}`);
            const active = Hypr.activeClient;
            if (isEnabled(ws) && active?.workspace.name === specialName(ws))
                commands.push(...promote(ws, active.address));
        }

        // Stage mode lasts as long as the workspace: once it is gone (no window
        // on stage nor backstage), it comes back as a regular workspace.
        const alive = enabled.filter(ws => Hypr.workspaces.some(w => w.id === ws) || stripOf(ws).length > 0);
        if (alive.length !== enabled.length) {
            enabled = alive;
            save();
        }

        // Hyprland floats a tiled window while it is dragged (Super+drag), and may
        // already move it to the screen under the cursor. Its workspace keeps it on
        // stage until the drop: otherwise the next window would step in and take
        // the focus from the drag.
        const active = Hypr.activeClient;
        const dragged = active?.floating
            ? enabled.find(ws => root.staged[ws] === active.address) ?? -1
            : -1;
        const stagedNow = {};

        const focused = focusedWorkspace();
        for (const ws of enabled) {
            if (ws === dragged) {
                stagedNow[ws] = active.address;
                continue;
            }
            const staged = onStage(ws);
            const calm = animate([...staged, ...stripOf(ws)].map(c => c.address), false);
            if (staged.length > 1) {
                commands.push(...calm);
                // The most recently focused window (usually the one just opened) keeps the stage.
                const keep = staged.reduce((a, b) => a.focusHistoryID <= b.focusHistoryID ? a : b);
                stagedNow[ws] = keep.address;
                for (const c of staged)
                    if (c !== keep)
                        commands.push(`movetoworkspacesilent ${specialName(ws)},address:${c.address}`);
            } else if (staged.length === 0 && Hypr.monitors.some(m => m.activeWorkspace.id === ws)) {
                // The stage window was closed or moved away: the next one steps in.
                const next = stripOf(ws)[0];
                if (next) {
                    commands.push(...calm);
                    commands.push(...bringBack(ws, [next.address]));
                    if (ws === focused)
                        commands.push(`focuswindow address:${next.address}`);
                }
            } else if (staged.length === 1 && !staged[0].fullscreen) {
                stagedNow[ws] = staged[0].address;
                const fitting = fit(staged[0], stripOf(ws));
                if (fitting.length > 0)
                    commands.push(...calm, ...fitting);
            } else if (staged.length === 1) {
                stagedNow[ws] = staged[0].address;
            }
        }
        root.staged = stagedNow;
        run(commands);
    }


    // --- Wiring ---

    Connections {
        target: Hypr

        function onRefreshed(): void {
            root.reconcile();
        }
    }

    Timer {
        id: settle
        interval: 200
        onTriggered: Hypr.refresh()
    }


    // --- Persistence ---

    function save(): void {
        store.setText(JSON.stringify({ enabled: root.enabled }));
    }

    Process {
        running: true
        command: ["mkdir", "-p", root.stateDir]
        onExited: store.path = root.stateDir + "/stage.json"
    }

    FileView {
        id: store

        onLoaded: {
            try {
                root.enabled = JSON.parse(text()).enabled ?? [];
            } catch (e) {
                console.warn("workspace-manager: invalid stage state:", e);
            }
            root.loaded = true;
            Hypr.refresh();
        }
        onLoadFailed: {
            root.loaded = true;
            Hypr.refresh();
        }
    }
}
