const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Capability = struct {
    name: []const u8,
    about: []const u8,
    services: []const []const u8,
};

pub const table = [_]Capability{
    .{ .name = "push", .about = "remote notifications from APNs", .services = &.{"com.apple.apsd"} },
    .{ .name = "location", .about = "Core Location, `simctl location`, significant places", .services = &.{ "com.apple.locationd", "com.apple.routined" } },
    .{ .name = "icloud", .about = "CloudKit, iCloud Drive, key-value store, iCloud Keychain, shared photo streams", .services = &.{
        "com.apple.bird",                                            "com.apple.cdpd",                       "com.apple.ckdiscretionaryd",
        "com.apple.cksharingmanagementd",                            "com.apple.cloudd",                     "com.apple.cloudphotod",
        "com.apple.cloudsettingssyncagent",                          "com.apple.icloudmailagent",            "com.apple.icloudsubscriptionoptimizerd",
        "com.apple.protectedcloudstorage.protectedcloudkeysyncing", "com.apple.SecureBackupDaemon",         "com.apple.security.cloudkeychainproxy3",
        "com.apple.syncdefaultsd",                                   "com.apple.itunescloudd",               "com.apple.mediastream.mstreamd",
    } },
    .{ .name = "apple-id", .about = "an Apple Account on the device, Sign in with Apple, setup and follow-up prompts", .services = &.{
        "com.apple.akd", "com.apple.appleaccountd", "com.apple.appleaccounttransparencyd", "com.apple.followupd", "com.apple.purplebuddy.budd",
    } },
    .{ .name = "siri", .about = "Siri, dictation and spoken voices", .services = &.{
        "com.apple.assistant_cdmd", "com.apple.assistant_service", "com.apple.corespeechd", "com.apple.siriinferenced",
        "com.apple.siriknowledged", "com.apple.sirittsd",          "com.apple.voiced",      "com.apple.voicebankingd",
    } },
    .{ .name = "shortcuts", .about = "App Intents, App Shortcuts and the Shortcuts actions", .services = &.{
        "com.apple.linkd", "com.apple.siriactionsd", "com.apple.remoteappintentsd", "com.apple.toolkitd",
    } },
    .{ .name = "intelligence", .about = "Apple Intelligence, Foundation Models, Image Playground, on-device language and ML models", .services = &.{
        "com.apple.generativeexperiencesd",          "com.apple.GenerativeFunctions.agentstored", "com.apple.imageplaygroundd",
        "com.apple.intelligencecontextd",            "com.apple.intelligenceflowd",               "com.apple.intelligenceplatformd",
        "com.apple.intelligencetasksd",              "com.apple.knowledgeconstructiond",          "com.apple.ModelCatalogAgent",
        "com.apple.modelcatalogd",                   "com.apple.modelmanagerd",                   "com.apple.mlhostd",
        "com.apple.mlruntimed",                      "com.apple.naturallanguaged",                "com.apple.textunderstandingd",
        "com.apple.callintelligenced",
    } },
    .{ .name = "spotlight", .about = "Spotlight and Core Spotlight indexing, Siri Suggestions, people and usage signals", .services = &.{
        "com.apple.corespotlightservice", "com.apple.fileindexerd",            "com.apple.hybridsearchd",               "com.apple.parsec-fbf",
        "com.apple.parsecd",              "com.apple.proactiveeventtrackerd",  "com.apple.searchd",                     "com.apple.searchtoold",
        "com.apple.spotlightknowledged",  "com.apple.spotlightknowledged.updater", "com.apple.suggestd",                "com.apple.biomed",
        "com.apple.biomesyncd",           "com.apple.peopled",
    } },
    .{ .name = "health", .about = "HealthKit and Fitness", .services = &.{
        "com.apple.activityawardsd",       "com.apple.activitysharingd",       "com.apple.fitcore",         "com.apple.fitcore.session",
        "com.apple.fitnesscoachingd",      "com.apple.fitnessintelligenced",   "com.apple.healthappd",      "com.apple.healthcontentd",
        "com.apple.healthd",               "com.apple.healtheventsd",          "com.apple.healthrecordsd",
    } },
    .{ .name = "home", .about = "HomeKit", .services = &.{ "com.apple.homed", "com.apple.homeeventsd" } },
    .{ .name = "maps", .about = "the Maps app's sync, push and destinations; MapKit itself keeps working", .services = &.{
        "com.apple.geoanalyticsd", "com.apple.maps.destinationd", "com.apple.Maps.geocorrectiond", "com.apple.Maps.mapspushd", "com.apple.Maps.mapssyncd", "com.apple.navd",
    } },
    .{ .name = "calls", .about = "CallKit, FaceTime, Messages and shared Focus status", .services = &.{
        "com.apple.announced",                      "com.apple.avconferenced",                 "com.apple.facetimemessagestored",
        "com.apple.identityservicesd",              "com.apple.ids_simd",                      "com.apple.imautomatichistorydeletionagent",
        "com.apple.imcore.imtransferagent",         "com.apple.StatusKitAgent",                "com.apple.telephonyutilities.callservicesd",
    } },
    .{ .name = "screen-time", .about = "Screen Time, Family Controls, Managed Settings, Device Activity", .services = &.{
        "com.apple.asktod",                 "com.apple.dmd",                   "com.apple.familycircled",   "com.apple.FamilyControlsAgent",
        "com.apple.familynotification",     "com.apple.ManagedSettingsAgent",  "com.apple.ScreenTimeAgent", "com.apple.ScreenTimeSettingsAgent",
        "com.apple.UsageTrackingAgent",
    } },
    .{ .name = "wallet", .about = "Apple Pay, Wallet passes, FinanceKit, identity in Wallet", .services = &.{
        "com.apple.coreidvd", "com.apple.financed", "com.apple.finhealthd", "com.apple.merchantd", "com.apple.passd",
    } },
    .{ .name = "games", .about = "Game Center, game controllers and saved games", .services = &.{
        "com.apple.GameController.gamecontrollerd", "com.apple.gamed", "com.apple.gamesaved",
    } },
    .{ .name = "ads", .about = "SKAdNetwork, AdAttributionKit and promoted content", .services = &.{
        "com.apple.ap.adprivacyd", "com.apple.ap.promotedcontentd", "com.apple.webkit.adattributiond",
    } },
    .{ .name = "device-check", .about = "DeviceCheck and App Attest", .services = &.{"com.apple.devicecheckd"} },
    .{ .name = "watch", .about = "a paired Apple Watch and WatchConnectivity", .services = &.{
        "com.apple.companiond", "com.apple.nanobackupd", "com.apple.nanoregistrylaunchd", "com.apple.nanotimekitcompaniond", "com.apple.wcd",
    } },
    .{ .name = "weather", .about = "WeatherKit and the weather widgets", .services = &.{"com.apple.weatherd"} },
    .{ .name = "photo-analysis", .about = "the Photos app's scene and face analysis; picking and saving photos keep working", .services = &.{
        "com.apple.mediaanalysisd", "com.apple.mediaanalysisd.service", "com.apple.photoanalysisd", "com.apple.photosface",
    } },
    .{ .name = "music", .about = "MusicKit and ShazamKit", .services = &.{ "com.apple.musicd", "com.apple.shazamd", "com.apple.shazameventsd" } },
    .{ .name = "system-assets", .about = "downloads of system assets: languages for Translation, voices, fonts, models", .services = &.{
        "com.apple.accessibility.axassetsd", "com.apple.jetpackassetd", "com.apple.managedassetsd", "com.apple.mobileassetd", "com.apple.triald",
    } },
    .{ .name = "system-apps", .about = "the system's own apps and reporting: News, Tips, Mail, Find My, CarPlay, feedback, diagnostics", .services = &.{
        "com.apple.avatarsd",                           "com.apple.bookdatastored",         "com.apple.businessservicesd",
        "com.apple.carkitd",                            "com.apple.communicationtrustd",    "com.apple.countryd",
        "com.apple.deviceaccessd",                      "com.apple.diagnosticextensionsd",  "com.apple.email.maild",
        "com.apple.exchangesyncd",                      "com.apple.feedbackd",              "com.apple.findmy.findmylocated",
        "com.apple.ind",                                "com.apple.managedconfiguration.passcodenagd", "com.apple.newsd",
        "com.apple.rapportd",                           "com.apple.RemoteManagementAgent",  "com.apple.remotemanagementd",
        "com.apple.replicatord",                        "com.apple.rtcreportingd",          "com.apple.securityuploadd",
        "com.apple.sociallayerd",                       "com.apple.sosd",                   "com.apple.stickersd",
        "com.apple.storagedatad",                       "com.apple.tipsd",                  "com.apple.tvremoted",
    } },
};

pub const essential = [_][]const u8{
    "com.apple.SpringBoard",           "com.apple.backboardd",           "com.apple.runningboardd",
    "com.apple.assetsd",               "com.apple.tccd",                 "com.apple.lsd",
    "com.apple.cfprefsd.xpc.daemon",   "com.apple.nsurlsessiond",        "com.apple.usernotificationsd",
    "com.apple.containermanagerd",     "com.apple.mobile.installd",      "com.apple.nanoregistryd",
    "com.apple.sleepd",                "com.apple.chronod",              "com.apple.splashboard",
};

pub const everything = "all";

pub fn lookup(name: []const u8) ?Capability {
    for (table) |capability| {
        if (std.mem.eql(u8, capability.name, name)) return capability;
    }
    return null;
}

pub fn isService(word: []const u8) bool {
    return std.mem.indexOfScalar(u8, word, '.') != null;
}

pub fn known(word: []const u8) bool {
    return isService(word) or lookup(word) != null;
}

pub fn names(arena: Allocator) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, table.len);
    for (table, out) |capability, *name| name.* = capability.name;
    return out;
}

pub fn expand(arena: Allocator, words: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (words) |word| {
        if (isService(word)) {
            try appendNew(arena, &out, word);
        } else if (lookup(word)) |capability| {
            for (capability.services) |service| try appendNew(arena, &out, service);
        }
    }
    return out.items;
}

pub fn without(arena: Allocator, services: []const []const u8, removed: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (services) |service| {
        if (!contains(removed, service)) try out.append(arena, service);
    }
    return out.items;
}

fn appendNew(arena: Allocator, out: *std.ArrayList([]const u8), service: []const u8) Allocator.Error!void {
    if (!contains(out.items, service)) try out.append(arena, service);
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, entry, item)) return true;
    }
    return false;
}

test "every capability has a lowercase name of its own, a description and services" {
    for (table, 0..) |capability, i| {
        try std.testing.expect(capability.name.len > 0 and capability.about.len > 0 and capability.services.len > 0);
        for (capability.name) |c| try std.testing.expect(std.ascii.isLower(c) or c == '-');
        try std.testing.expect(!isService(capability.name));
        try std.testing.expect(!std.mem.eql(u8, capability.name, everything));
        for (table[i + 1 ..]) |other| {
            if (std.mem.eql(u8, capability.name, other.name)) {
                std.debug.print("two capabilities are both called {s}, so a task asking for one gets whichever comes first\n", .{capability.name});
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "no capability holds a service the simulator cannot boot or draw its home screen without" {
    for (table) |capability| {
        for (capability.services) |service| {
            try std.testing.expect(std.mem.startsWith(u8, service, "com.apple."));
            if (contains(&essential, service)) {
                std.debug.print("{s} puts {s} on the list to switch off; without it the simulator never finishes booting or spins its home screen\n", .{ capability.name, service });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "expanding capabilities and service names keeps the first order and drops repeats" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const services = try expand(arena, &.{ "location", "com.example.indexer", "push", "com.apple.apsd", "nonsense" });
    try std.testing.expectEqual(@as(usize, 4), services.len);
    try std.testing.expectEqualStrings("com.apple.locationd", services[0]);
    try std.testing.expectEqualStrings("com.apple.routined", services[1]);
    try std.testing.expectEqualStrings("com.example.indexer", services[2]);
    try std.testing.expectEqualStrings("com.apple.apsd", services[3]);

    const kept = try without(arena, services, &.{"com.apple.routined"});
    try std.testing.expectEqual(@as(usize, 3), kept.len);
    try std.testing.expect(known("push") and known("com.example.x") and !known("pushes"));
}
