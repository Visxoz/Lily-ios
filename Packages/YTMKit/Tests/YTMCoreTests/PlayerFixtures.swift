import Foundation
import Testing
@testable import YTMCore

/// A miniature player shaped like YouTube's, with code the scrambler does not need.
let testPlayer = #"""
var _yt_player={};(function(g){var window=this;
var helper = function(x) { return x.split("").reverse().join(""); };
var unused = function() { return 42; };
function Url(base) { this.params = {}; }
Url.prototype.set = function(k, v) { this.params[k] = v; };
Url.prototype.get = function(k) { return this.params[k]; };
Url.prototype.clone = function() { return this; };
Url.prototype.unscramble = function() { if (this.params.n) this.params.n = helper(this.params.n); if (this.params.s) this.params.s = encodeURIComponent(helper(decodeURIComponent(this.params.s))); };
var marker = { mark: function() {} };
g.make = function(base, key, value) { marker.mark("alr", "yes"); var u = new Url(base); if (value !== undefined) u.set(key, value); return u; };
g.other = function() { return unused(); };
init();
})(_yt_player);
"""#

func trimmed(_ player: String) throws -> String {
    try PlayerTrimmer(Array(player.utf8)).whole
}
