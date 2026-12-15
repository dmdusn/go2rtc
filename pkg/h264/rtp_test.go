package h264

import (
	"encoding/binary"
	"testing"

	"github.com/AlexxIT/go2rtc/pkg/core"
	"github.com/pion/rtp"
	"github.com/stretchr/testify/require"
)

func TestRTPDepayFUA(t *testing.T) {
	// Create a FU-A fragment. The FU header contains the NAL unit
	// type and the Start (0x80) and End (0x40) bits.
	fu := func(seq uint16, ts uint32, header byte, data ...byte) *rtp.Packet {
		return &rtp.Packet{
			Header: rtp.Header{
				Version:        2,
				SequenceNumber: seq,
				Timestamp:      ts,
				Marker:         header&0x40 != 0,
			},
			Payload: append([]byte{0x60 | fuaNALUType, header}, data...),
		}
	}

	// Create a non-fragmented NAL unit.
	nal := func(seq uint16, ts uint32, marker bool, data ...byte) *rtp.Packet {
		return &rtp.Packet{
			Header: rtp.Header{
				Version:        2,
				SequenceNumber: seq,
				Timestamp:      ts,
				Marker:         marker,
			},
			Payload: data,
		}
	}

	tests := []struct {
		name    string
		packets []*rtp.Packet
		want    [][]byte
	}{
		{
			name: "valid_fragments",
			packets: []*rtp.Packet{
				fu(10, 100, 0x81, 0x11), // start
				fu(11, 100, 0x01, 0x22), // middle
				fu(12, 100, 0x41, 0x33), // end
			},
			want: [][]byte{
				{0, 0, 0, 4, 0x61, 0x11, 0x22, 0x33},
			},
		},
		{
			name: "missing_start",
			packets: []*rtp.Packet{
				// A consumer joins in the middle of an IDR.
				fu(10, 100, 0x05, 0x11),
				fu(11, 100, 0x45, 0x22),
			},
			want: nil,
		},
		{
			name: "missing_start_recovery",
			packets: []*rtp.Packet{
				// Ignore the incomplete IDR.
				fu(10, 100, 0x05, 0x11),
				fu(11, 100, 0x45, 0x22),

				// Accept the next complete NAL unit.
				fu(12, 200, 0x81, 0x33),
				fu(13, 200, 0x41, 0x44),
			},
			want: [][]byte{
				{0, 0, 0, 3, 0x61, 0x33, 0x44},
			},
		},
		{
			name: "missing_end",
			packets: []*rtp.Packet{
				fu(10, 100, 0x81, 0x11),

				// A new start must discard the unfinished NAL
				// even if sequence numbers are continuous.
				fu(11, 200, 0x81, 0x22),
				fu(12, 200, 0x41, 0x33),
			},
			want: [][]byte{
				{0, 0, 0, 3, 0x61, 0x22, 0x33},
			},
		},
		{
			name: "missing_middle",
			packets: []*rtp.Packet{
				fu(10, 100, 0x81, 0x11),
				// Sequence number 11 is missing.
				fu(12, 100, 0x41, 0x33),
			},
			want: nil,
		},
		{
			name: "missing_middle_recovery",
			packets: []*rtp.Packet{
				fu(10, 100, 0x81, 0x11),
				fu(12, 100, 0x41, 0x33),

				// The next NAL must not contain stale fragments. It is an
				// IDR because this fork waits for a keyframe after a loss.
				fu(13, 200, 0x85, 0x44),
				fu(14, 200, 0x45, 0x55),
			},
			want: [][]byte{
				{0, 0, 0, 3, 0x65, 0x44, 0x55},
			},
		},
		{
			name: "out_of_order",
			packets: []*rtp.Packet{
				fu(10, 100, 0x81, 0x11),
				fu(12, 100, 0x01, 0x33),
				fu(11, 100, 0x01, 0x22),
				fu(13, 100, 0x41, 0x44),
			},
			want: nil,
		},
		{
			name: "duplicate_fragment",
			packets: []*rtp.Packet{
				fu(10, 100, 0x81, 0x11),
				fu(11, 100, 0x01, 0x22),
				fu(11, 100, 0x01, 0x22),
				fu(12, 100, 0x41, 0x33),
			},
			want: nil,
		},
		{
			name: "sequence_number_wraparound",
			packets: []*rtp.Packet{
				fu(65534, 100, 0x81, 0x11),
				fu(65535, 100, 0x01, 0x22),
				fu(0, 100, 0x41, 0x33),
			},
			want: [][]byte{
				{0, 0, 0, 4, 0x61, 0x11, 0x22, 0x33},
			},
		},
		{
			name: "interrupted_by_single_nal",
			packets: []*rtp.Packet{
				fu(10, 100, 0x81, 0x11),

				// A non-fragmented NAL interrupts the FU-A.
				nal(11, 200, true, 0x61, 0x22),

				// The old FU-A must no longer be active.
				fu(12, 100, 0x41, 0x33),

				// Verify that fragmentation still works.
				fu(13, 300, 0x81, 0x44),
				fu(14, 300, 0x41, 0x55),
			},
			want: [][]byte{
				{0, 0, 0, 2, 0x61, 0x22},
				{0, 0, 0, 3, 0x61, 0x44, 0x55},
			},
		},
		{
			name: "discard_incomplete_access_unit",
			packets: []*rtp.Packet{
				// Buffer a NAL without the marker bit.
				nal(10, 100, false, 0x61, 0x11),

				// The next NAL is fragmented and damaged.
				fu(11, 100, 0x81, 0x22),
				fu(13, 100, 0x41, 0x33),

				// The previous access unit must be discarded. The next one
				// is an IDR because this fork waits for a keyframe after a loss.
				nal(14, 200, true, 0x65, 0x44),
			},
			want: [][]byte{
				{0, 0, 0, 2, 0x65, 0x44},
			},
		},
		{
			name: "single_nal",
			packets: []*rtp.Packet{
				nal(10, 100, true, 0x61, 0x11),
				nal(11, 200, true, 0x61, 0x22),
			},
			want: [][]byte{
				{0, 0, 0, 2, 0x61, 0x11},
				{0, 0, 0, 2, 0x61, 0x22},
			},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var got [][]byte

			handler := RTPDepay(
				&core.Codec{
					Name:      core.CodecH264,
					ClockRate: 90000,
				},
				func(packet *core.Packet) {
					require.Equal(t, uint8(RTPPacketVersionAVC), packet.Version)

					// Copy the payload because RTPDepay may reuse its buffer.
					got = append(got, append([]byte(nil), packet.Payload...))
				},
			)

			for _, packet := range tt.packets {
				handler(packet)
			}

			require.Equal(t, tt.want, got)
		})
	}
}

// fragmentedIDR returns one big AVCC IDR NAL and its FU-A RTP packets.
func fragmentedIDR(t *testing.T) (avcc []byte, packets []*rtp.Packet) {
	t.Helper()

	nalu := make([]byte, 3000)
	nalu[0] = 0x65 // IDR, nal_ref_idc=3
	for i := 1; i < len(nalu); i++ {
		nalu[i] = byte(i)
	}
	avcc = make([]byte, 4+len(nalu))
	binary.BigEndian.PutUint32(avcc, uint32(len(nalu)))
	copy(avcc[4:], nalu)

	payloader := &Payloader{IsAVC: true}
	payloads := payloader.Payload(200, avcc)
	require.Greater(t, len(payloads), 3, "expected the NAL to be fragmented")

	for i, p := range payloads {
		packets = append(packets, &rtp.Packet{
			Header:  rtp.Header{Version: 2, Marker: i == len(payloads)-1, SequenceNumber: uint16(i)},
			Payload: p,
		})
	}
	return
}

func depay(t *testing.T) (core.HandlerFunc, *[][]byte) {
	t.Helper()
	var got [][]byte
	handler := RTPDepay(&core.Codec{Name: core.CodecH264}, func(packet *rtp.Packet) {
		got = append(got, packet.Payload)
	})
	return handler, &got
}

// renumber gives packets consecutive sequence numbers starting at first.
func renumber(packets []*rtp.Packet, first uint16) []*rtp.Packet {
	out := make([]*rtp.Packet, len(packets))
	for i, p := range packets {
		c := *p
		c.SequenceNumber = first + uint16(i)
		out[i] = &c
	}
	return out
}

// pFrame is a single-NAL P-frame packet that completes an access unit.
func pFrame(seq uint16) *rtp.Packet {
	return &rtp.Packet{
		Header:  rtp.Header{Version: 2, Marker: true, SequenceNumber: seq},
		Payload: []byte{0x41, 0x9a, 0x00, 0x11, 0x22},
	}
}

// A fragment lost from the middle of an IDR must not produce a keyframe with
// a hole in it; the next complete IDR is passed on.
func TestRTPDepayDropsIDRWithLostFragment(t *testing.T) {
	avcc, packets := fragmentedIDR(t)
	handler, got := depay(t)

	damaged := renumber(packets, 100)
	for i, p := range damaged {
		if i == 2 {
			continue // lost in transit
		}
		handler(p)
	}
	require.Empty(t, *got, "an IDR missing a fragment was passed on")

	for _, p := range renumber(packets, 100+uint16(len(packets))) {
		handler(p)
	}
	require.Len(t, *got, 1)
	require.Equal(t, avcc, (*got)[0])
}

// After any loss, dependent pictures are dropped until a keyframe arrives.
func TestRTPDepayWaitsForKeyframeAfterLoss(t *testing.T) {
	avcc, packets := fragmentedIDR(t)
	handler, got := depay(t)

	n := uint16(len(packets))
	for _, p := range renumber(packets, 0) {
		handler(p)
	}
	handler(pFrame(n))
	require.Len(t, *got, 2, "clean IDR and P-frame should pass")

	handler(pFrame(n + 2)) // n+1 was lost
	handler(pFrame(n + 3))
	require.Len(t, *got, 2, "P-frames after a loss must be dropped")

	for _, p := range renumber(packets, n+4) {
		handler(p)
	}
	handler(pFrame(n + 4 + n))
	require.Len(t, *got, 4, "recovery keyframe and the P-frame after it should pass")
	require.Equal(t, avcc, (*got)[2])
}

// A sequence number wrapping from 65535 to 0 is continuity, not loss.
func TestRTPDepaySequenceRollover(t *testing.T) {
	avcc, packets := fragmentedIDR(t)
	handler, got := depay(t)

	for _, p := range renumber(packets, 65535-uint16(len(packets)/2)) {
		handler(p)
	}
	require.Len(t, *got, 1)
	require.Equal(t, avcc, (*got)[0])
}
