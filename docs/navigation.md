# Grid navigation for a lockstep game

Use one distance field for all units with the same destination. A field takes one breadth-first search, whether one soldier or a thousand share the order. Rebuild it when the order or terrain changes. Each simulation turn calls `navigation::step` once for **all** teams, so both sides compete for the same space.

## Send a squad around a wall

Save this program as `squad.goose` and run `./build.sh squad.goose && ./build/squad`. The two units start at the upper left. They must pass through the opening at the bottom to reach cell 4.

```goose
import server.navigation;

fn main() {
    let walls: u8[15] = [
        0, 0, 1, 0, 0,
        0, 0, 1, 0, 0,
        0, 0, 0, 0, 0
    ];
    var distance: i32[15] = [0; 15];
    var queue: i32[15] = [0; 15];
    var scratch: navigation::Cell[15] = [navigation::Cell {}; 15];
    var units: navigation::Unit[2] = [
        navigation::Unit { cell: 0, group: 0 },
        navigation::Unit { cell: 1, group: 0 }
    ];
    if !navigation::field(5, 3, walls[..], 4, distance[..], queue[..]) { return; }
    for turn in 8 {
        let moved = navigation::step(5, 3, walls[..], distance[..], units[..], scratch[..], turn);
        print("turn ", turn, " moved ", moved, " positions ", units[0].cell, " ", units[1].cell);
    }
}
```

Coordinates start at zero. A cell index is `y * width + x`. A byte of zero in the map marks walkable ground. Any other byte marks a wall. Units occupy one cell and can move one cell north, east, south or west per turn.

## Set orders

Let `N = width * height`. Use positive dimensions and at most 2,147,483,647 cells. The map has exactly `N` entries. Supply separate buffers for the map, distances, queue, units and scratch.

| Call or field | Contract |
| --- | --- |
| `field(width, height, walls, goal, distance, queue)` | Write one `i32[N]` field. Supply an `i64` goal index and a reusable queue of at least `N` values of type `i32`. |
| `field_many(width, height, walls, goals, distance, queue)` | Use a nonempty slice of `i64` goals. Each cell stores the number of steps to its nearest goal. Duplicates are allowed. |
| `distance[cell]` | Zero at a goal, positive on a route, -1 for a wall or an unreachable cell. A unit disconnected from all goals holds its position. |
| `unit.group` | Select a zero-based field, or use -1 to hold position. Group can represent a team, a squad or any shared order. |
| `unit.cell` | Current position. Use -1 for an absent unit to keep other indices stable. |

Both builders return false for invalid dimensions or buffers, empty goals, or any blocked or out-of-range goal. Failure leaves the previous field and queue intact. Reject invalid orders before changing the recorded command. If the terrain has changed, rebuild affected fields before the next step. A stale distance field can send units along an obsolete route.

For several groups, allocate `i32[group_count * N]` and build field `g` into `fields[g * N..(g + 1) * N]`. Reuse one queue. Pass the entire distance array to `step`. A single occupied target can only admit one unit. For a formation, give `field_many` a row of destinations. For an attack order on a blocked building, pass walkable cells within attack range.

## Resolve one turn

`step(width, height, walls, fields, units, scratch, turn)` takes a nonnegative `i64` simulation turn and at least `N` values of type `navigation::Cell`. It returns the number of units moved. A return of -1 indicates invalid dimensions, buffer sizes, turn, group, placement on a wall, duplicate occupation or an out-of-range cell. On failure it leaves all units unchanged.

1. Empty cells admit one adjacent unit that can get closer to its goal. The newly vacated cell can admit another unit in the same turn. This lets a long convoy advance together.
2. The turn number rotates the order of cells and competing directions. A four-unit cycle may rotate when the sum of remaining distances decreases. Units can yield into side bays, spread across equivalent lanes and take a short detour around a stationary blocker.
3. The simulation applies the planned moves simultaneously. Units cannot overlap, swap head-on across an edge or move twice in one turn.

These are local decisions. A long blocked corridor can still jam, and an individual detour can temporarily increase the remaining distance. Give traffic passing lanes, spread large squads across several goals and model permanent obstacles in the terrain. Use the movement count or track stalled units to decide when the game should issue a new order.

## Save, replay and measure

Save the terrain, dimensions, group orders, unit identities with their cells and groups, and the next simulation turn. Rebuild the fields after restore. The queue and scratch are disposable. A replay uses the same turn numbers and order changes even when a client renders more slowly. Keep peers on the same simulation version, since a change to tie-breaking changes the replay.

For `N` cells, `G` goal entries and `U` unit slots, each field build takes O(N + G) time. A turn takes O(N + U) time, including at most three passes through the vacancy queue. Each field uses four bytes per cell. All working buffers are caller-owned.

Run `./build.sh tests/navigation_test.goose bench/navigation.goose`, then `./build/navigation_test` and `./build/navigation`. The tests compare every 3×3 wall pattern and valid goal against a separate shortest-path calculation. They also check a 4,095-unit convoy and two opposing armies on a full 4,096-cell map. The benchmark reports field construction and turn times separately for 4,096 units crossing a 128×128 map with gates. It measures simulation only. Budget additional time for game rules, network traffic and serialization.
