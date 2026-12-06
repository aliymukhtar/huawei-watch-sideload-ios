import app from '@system.app';
import bridge from '../../common/bridge.js';

var ARROWS = {
    L: '<-',
    R: '->',
    SL: '\\',
    SR: '/',
    U: 'U',
    S: '^',
    ARR: 'OK'
};

export default {
    data: {
        tab: 'nav',
        canvasFlip: true,
        largeText: false,
        maneuverArrow: '^',
        navDist: '--',
        navInstruction: 'Start navigation on iPhone',
        navRem: '--',
        navEta: '--:--',
        zoomLabel: '300m',
        songTitle: 'Not Playing',
        songArtist: 'Apple Music',
        playing: false,
        playlists: [],
        plTotal: 0,
        plOffset: 0
    },

    onReady() {
        var self = this;
        bridge.listen(function (msg) {
            self.onPhoneMessage(msg);
        });
        bridge.start();
        bridge.send({ t: 'nav_sync' });
        bridge.send({ t: 'music_status' });
    },

    onDestroy() {
        bridge.stop();
    },

    onSwipe(e) {
        if (e.direction === 'right') {
            app.terminate();
        }
    },

    selectNav() {
        this.tab = 'nav';
        bridge.send({ t: 'nav_sync' });
    },

    selectMusic() {
        this.tab = 'music';
        bridge.send({ t: 'music_status' });
        if (this.playlists.length === 0) {
            this.loadPlaylists(0);
        }
    },

    zoomIn() {
        bridge.send({ t: 'nav_zoom', dir: -1 });
    },

    zoomOut() {
        bridge.send({ t: 'nav_zoom', dir: 1 });
    },

    toggleFont() {
        this.largeText = !this.largeText;
    },

    musicPrev() {
        bridge.send({ t: 'music_cmd', cmd: 'prev' });
    },

    musicToggle() {
        bridge.send({ t: 'music_cmd', cmd: 'toggle' });
    },

    musicNext() {
        bridge.send({ t: 'music_cmd', cmd: 'next' });
    },

    loadPlaylists(offset) {
        this.plOffset = offset < 0 ? 0 : offset;
        bridge.send({ t: 'music_playlists', offset: this.plOffset, limit: 4 });
    },

    reloadPlaylists() {
        this.loadPlaylists(this.plOffset);
    },

    prevPage() {
        if (this.plOffset >= 4) {
            this.loadPlaylists(this.plOffset - 4);
        }
    },

    nextPage() {
        if (this.plOffset + 4 < this.plTotal) {
            this.loadPlaylists(this.plOffset + 4);
        }
    },

    pickPlaylist(index) {
        bridge.send({ t: 'music_play_playlist', i: index });
    },

    onPhoneMessage(msg) {
        if (msg.t === 'nav') {
            this.maneuverArrow = ARROWS[msg.m] || '^';
            this.navDist = msg.d || '--';
            this.navInstruction = msg.i || '';
            this.navRem = msg.rem || '--';
            this.navEta = msg.eta || '--:--';
            this.zoomLabel = (msg.z || 300) + 'm';
            this.drawRoute(msg.pts || []);
        } else if (msg.t === 'nav_off') {
            this.maneuverArrow = '^';
            this.navDist = '--';
            this.navInstruction = 'Start navigation on iPhone';
            this.navRem = '--';
            this.navEta = '--:--';
            this.drawRoute([]);
        } else if (msg.t === 'music_status') {
            this.songTitle = msg.title || 'Not Playing';
            this.songArtist = msg.artist || 'Apple Music';
            this.playing = !!msg.playing;
        } else if (msg.t === 'music_playlists') {
            this.plTotal = msg.total || 0;
            this.plOffset = msg.offset || 0;
            this.playlists = msg.items || [];
        } else if (msg.t === 'music_ack') {
            if (msg.ok) {
                this.songTitle = msg.n || this.songTitle;
                this.playing = true;
            }
        }
    },

    drawRoute(pts) {
        if (this.tab !== 'nav') {
            return;
        }
        // Swap canvases to avoid LiteOS canvas memory accumulation (no clearRect)
        this.canvasFlip = !this.canvasFlip;
        var self = this;
        setTimeout(function () {
            var el = self.canvasFlip ? self.$refs.mapA : self.$refs.mapB;
            if (!el) {
                return;
            }
            var ctx = el.getContext('2d');
            if (!ctx) {
                return;
            }
            // Subtle grid crosshairs
            ctx.strokeStyle = '#1e2a38';
            ctx.lineWidth = 1;
            ctx.beginPath();
            ctx.moveTo(196, 0);
            ctx.lineTo(196, 240);
            ctx.moveTo(0, 150);
            ctx.lineTo(392, 150);
            ctx.stroke();

            // Route polyline
            if (pts && pts.length >= 2) {
                ctx.strokeStyle = '#0a84ff';
                ctx.lineWidth = 8;
                ctx.beginPath();
                ctx.moveTo(pts[0][0] - 8, pts[0][1] - 5);
                for (var i = 1; i < pts.length; i++) {
                    ctx.lineTo(pts[i][0] - 8, pts[i][1] - 5);
                }
                ctx.stroke();
            }

            // Current user position arrow at (196, 150)
            ctx.fillStyle = '#30d158';
            ctx.beginPath();
            ctx.moveTo(196, 134);
            ctx.lineTo(208, 160);
            ctx.lineTo(196, 154);
            ctx.lineTo(184, 160);
            ctx.closePath();
            ctx.fill();
        }, 25);
    }
};
