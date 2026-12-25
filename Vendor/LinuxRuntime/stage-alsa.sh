#!/usr/bin/env bash
set -euo pipefail
: "${STAGE_DIR:?}"

log(){ printf '[alsa] %s\n' "$*" >&2; }

D="$STAGE_DIR/usr/share/alsa"
mkdir -p "$D"
cat > "$D/alsa.conf" <<'CONF'

defaults.ctl.card 0
defaults.pcm.card 0
defaults.pcm.device 0
defaults.pcm.subdevice -1
defaults.namehint.showall off
defaults.namehint.basic on
defaults.namehint.extended off

pcm.hw {
	@args [ CARD DEV SUBDEV ]
	@args.CARD { type string default "0" }
	@args.DEV { type integer default 0 }
	@args.SUBDEV { type integer default -1 }
	type hw
	card $CARD
	device $DEV
	subdevice $SUBDEV
	hint { show on description "Direct hardware device" }
}

pcm.plughw {
	@args [ CARD DEV SUBDEV ]
	@args.CARD { type string default "0" }
	@args.DEV { type integer default 0 }
	@args.SUBDEV { type integer default -1 }
	type plug
	slave.pcm {
		type hw
		card $CARD
		device $DEV
		subdevice $SUBDEV
	}
}

pcm.plug {
	@args [ SLAVE ]
	@args.SLAVE { type string }
	type plug
	slave.pcm $SLAVE
}

pcm.default {
	type hw
	card 0
	device 0
	hint { show on description "ImplusOS Audio" }
}

pcm.sysdefault {
	type hw
	card 0
	device 0
}

ctl.hw {
	@args [ CARD ]
	@args.CARD { type string default "0" }
	type hw
	card $CARD
}

ctl.default {
	type hw
	card 0
}

ctl.sysdefault {
	type hw
	card 0
}
CONF
log "wrote $D/alsa.conf"
