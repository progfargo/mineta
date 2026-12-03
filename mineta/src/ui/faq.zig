//! FAQ: the web app's answers that still hold on the phone. Installing,
//! updating, the account and the price went with the website.

const std = @import("std");
const lv = @import("lvgl");
const kit = @import("kit.zig");

/// versionName "<x>" in android/app/build.gradle, read when compiling.
const version = blk: {
    const gradle = @embedFile("app_gradle");
    const key = "versionName \"";
    const start = (std.mem.indexOf(u8, gradle, key) orelse @compileError("no versionName in build.gradle")) + key.len;
    const end = std.mem.indexOfScalarPos(u8, gradle, start, '"') orelse @compileError("versionName is not closed");
    break :blk gradle[start..end];
};

const Entry = struct { question: [*:0]const u8, answer: []const [*:0]const u8 };

const entries = [_]Entry{
    .{
        .question = "What is a location?",
        .answer = &.{
            "A location is a spot you save — a corner where you know you can usually find work, such as a taxi rank, a busy street, a hotel or a station. Tap the spot on the map, press the + button and give it a name. That is how a place that has paid you gets recorded.",
            "Mineta keeps your locations on the phone and lists them under Favorites: the ones worth driving to at this hour first, then the rest, each group nearest first by straight-line distance. The eye button shows them on the map as pins. When a fare drops you off in a distant part of the city, you can see at a glance which of your spots is closest and head there.",
        },
    },
    .{
        .question = "What is the best waiting spot?",
        .answer = &.{
            "Mineta can mark up to three points that are easy to leave in any direction. Tap a point on the map, then press the car button: the spots are worked out around that point. The best one is blue and the other two green; the arrow shows which way to park. Tap a spot and the page you land on says the same thing in words.",
            "Dispatch systems usually give a job to the driver with the shortest estimated pickup time, so a spot you can leave quickly improves your chances of the next call. Two things Mineta does not know: how many other taxis are waiting on the same ground, and what the traffic is doing at this moment. Where cars are thick on the ground the call may still go to somebody else, however good the spot is.",
        },
    },
    .{
        .question = "How does Mineta find the best spots?",
        .answer = &.{
            "Mineta reads the road network around the point from OpenStreetMap and works out, for every candidate point on the streets nearby, the average driving time from it to the roads around it. The cost is not plain distance: the physical conditions are priced in seconds. A traffic light costs 25, a U-turn 45, a left turn 20 and a right turn 5, and one-way streets are followed the way traffic actually runs. Each side of a two-way street is judged separately, because the two directions rarely score the same. The points that reach the surrounding area at the lowest average cost are the ones offered.",
            "Some roads are left out because a taxi cannot wait on them: motorways and their ramps, bridges and tunnels, wide avenues — three lanes or more in one direction — the halves of a divided road, unnamed junction slip roads, and dead ends. A dead end here means a pocket of streets with one way in and out of it; the exit time can look excellent and no traffic passes at all. If a good-looking avenue is never suggested, this is why. Where a stretch of ground has nothing else to offer, the wide roads come back in rather than leaving you with no answer.",
        },
    },
    .{
        .question = "How is the density estimated?",
        .answer = &.{
            "Mineta counts the places people come out of — restaurants, bars, cafés, nightclubs, offices, hotels, shopping malls, sights, rail stations and ferry piers — as OpenStreetMap records them, and weighs each one by the hour and by when it closes.",
            "It also counts the buildings, homes and workplaces alike, by their floor area: footprint times the number of floors, one floor where OpenStreetMap does not say. A densely built quarter is read as a densely populated one. The buildings weigh most in the morning, when people set off, less through the afternoon and evening, and not at all from two to four at night.",
            "The estimate carries no traffic data, no dispatch data and no record of what actually happened today. It is a model of where people are likely to be leaving from at this hour, to be read alongside your own experience of the city.",
        },
    },
    .{
        .question = "Why do my saved points show hours?",
        .answer = &.{
            "Under a saved point Mineta shows the stretch of the day the ground around it is worth driving to, in brackets. It is worked out from the places and buildings near that point and the hours they keep — not from anything you typed in. A star at the end of the row means that stretch includes the hour you are reading it in.",
            "The hours come from the same model as the colours on the map, so a point beside a row of restaurants reads late in the evening, a point among offices reads at going-home time and a point among blocks of flats with little else around reads in the morning. A point with nothing around it shows no hours at all.",
        },
    },
};

pub fn render() void {
    _ = kit.beginPage();
    for (entries) |e| {
        const c = kit.card(kit.page());
        _ = kit.bold(c, e.question);
        for (e.answer) |p| _ = kit.label(c, p);
    }
    // The web app's footer
    const f = kit.muted(kit.page(), "\u{a9} 2026 ionova.net \u{b7} ver " ++ version ++ " \u{b7} Claude power, human intent");
    lv.lv_obj_set_style_text_align(f, lv.LV_TEXT_ALIGN_CENTER, 0);
}
