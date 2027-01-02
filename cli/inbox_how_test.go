package main

import (
	"strings"
	"testing"
)

func topUse(task string) string {
	hits := matchCapabilities(capabilities(), task)
	if len(hits) == 0 {
		return "nothing"
	}
	return hits[0].Use
}

// discover.homelab-how: an agent never told about the inbox finds it from
// the words its person uses.
func TestHowRoutesAgentMessagingToInbox(t *testing.T) {
	for _, task := range []string{
		"send emo a message",
		"send a message to emo",
		"ask Ivan's agent",
		"message another user's agent",
		"check my inbox",
		"wait for a reply from Viktor",
		"send a message to another devvm user's agent",
	} {
		if got := topUse(task); !strings.HasPrefix(got, "homelab inbox") {
			t.Errorf("homelab how %q: top hit %q, want homelab inbox", task, got)
		}
	}
}

// discover.homelab-how, the other direction: personal chats on WhatsApp and
// Messenger stay with homelab message.
func TestHowInboxDoesNotStealPersonalMessaging(t *testing.T) {
	for _, task := range []string{
		"send a WhatsApp message",
		"message my mum on messenger",
	} {
		got := topUse(task)
		if strings.Contains(got, "homelab inbox") || !strings.Contains(got, "homelab message") {
			t.Errorf("homelab how %q: top hit %q, want homelab message", task, got)
		}
	}
}

// topUseWithoutInbox is the top hit with the inbox row removed: what
// homelab how answered before the inbox existed.
func topUseWithoutInbox(task string) string {
	var caps []capability
	for _, c := range capabilities() {
		if !strings.HasPrefix(c.Use, "homelab inbox") {
			caps = append(caps, c)
		}
	}
	hits := matchCapabilities(caps, task)
	if len(hits) == 0 {
		return "nothing"
	}
	return hits[0].Use
}

// discover.homelab-how: the inbox row's words are narrow, so phrases about
// personal chats, email, Slack or GitHub keep the top hit they had before.
func TestHowInboxDoesNotStealUnrelatedPhrases(t *testing.T) {
	for _, task := range []string{
		"send a message to my wife",
		"answer the unread slack message",
		"reply to the github issue conversation",
		"send an email to emo",
		"send a WhatsApp message",
		"message my mum on messenger",
	} {
		if got, want := topUse(task), topUseWithoutInbox(task); got != want {
			t.Errorf("homelab how %q: top hit %q, want %q as without the inbox row", task, got, want)
		}
	}
}

// discover.homelab-how: no other row's own intent routes to the inbox.
func TestHowInboxDoesNotStealOtherIntents(t *testing.T) {
	for _, c := range capabilities() {
		if strings.HasPrefix(c.Use, "homelab inbox") {
			continue
		}
		if got := topUse(c.Intent); strings.HasPrefix(got, "homelab inbox") {
			t.Errorf("homelab how %q (the intent of %q): top hit is the inbox", c.Intent, c.Use)
		}
	}
}

// discover.homelab-how: a task that names a chat app reaches the person on
// that app, even when it names a member. The inbox reaches their agent, so it
// never answers these, and they keep the top hit they had without it.
func TestHowInboxYieldsToNamedChatApps(t *testing.T) {
	for _, task := range []string{
		"message emo on whatsapp",
		"send a whatsapp message to emo",
		"message ivan on viber",
		"send viktor a messenger message",
		"message anca on instagram",
		"email emo",
		"send emo a text on telegram",
	} {
		got := topUse(task)
		if strings.HasPrefix(got, "homelab inbox") {
			t.Errorf("homelab how %q: top hit is the inbox, want the chat app's route", task)
		}
		if want := topUseWithoutInbox(task); got != want {
			t.Errorf("homelab how %q: top hit %q, want %q as without the inbox row", task, got, want)
		}
		for _, c := range matchCapabilities(capabilities(), task) {
			if strings.HasPrefix(c.Use, "homelab inbox") {
				t.Errorf("homelab how %q lists the inbox at all", task)
			}
		}
	}
}

// discover.homelab-how: a topic that happens to name mail, Slack, Signal,
// SMS or Facebook does not hide the inbox when the task is to ask another
// person's agent; a task sent on a named chat app still goes to homelab
// message.
func TestHowRoutesByChannelNotTopic(t *testing.T) {
	for _, tc := range []struct{ task, want string }{
		{"ask Ivan's agent about the mail server", "homelab inbox"},
		{"ask emo's agent whether the email template changed", "homelab inbox"},
		{"send emo a message about the slack bot", "homelab inbox"},
		{"wait for a reply from Viktor about the signal handler", "homelab inbox"},
		{"ask Ivan's agent whether the sms gateway or the facebook login broke", "homelab inbox"},
		{"send a WhatsApp message", "homelab message"},
		{"message my mum on messenger", "homelab message"},
		{"send a viber message to mum", "homelab message"},
		{"send a WhatsApp message to mum", "homelab message"},
		// The spec's own discover.homelab-how phrases.
		{"send a message to emo", "homelab inbox"},
		{"ask Ivan's agent", "homelab inbox"},
		{"message another user's agent", "homelab inbox"},
		{"check my inbox", "homelab inbox"},
		{"wait for a reply from Viktor", "homelab inbox"},
	} {
		if got := topUse(tc.task); !strings.HasPrefix(got, tc.want) {
			t.Errorf("homelab how %q: top hit %q, want %s", tc.task, got, tc.want)
		}
	}
}

// WhatsApp and Messenger requests reach homelab message with the right
// --via. They used to fall to the Viber, Instagram or vault rows.
func TestHowRoutesWhatsAppAndMessengerToMessage(t *testing.T) {
	for task, via := range map[string]string{
		"send a whatsapp to emo":           "--via wa",
		"send a WhatsApp message":          "--via wa",
		"read my whatsapp chat with mum":   "--via wa",
		"list my whatsapp contacts":        "--via wa",
		"message my mum on messenger":      "--via messenger",
		"read the facebook messenger chat": "--via messenger",
	} {
		if got := topUse(task); !strings.Contains(got, "homelab message") || !strings.Contains(got, via) {
			t.Errorf("homelab how %q: top hit %q, want homelab message %s", task, got, via)
		}
	}
}

// The message help points agents that want another person's agent at the
// inbox, so the two verbs are not confused.
func TestMessageHelpPointsAtTheInbox(t *testing.T) {
	if h := messageHelp(); !strings.Contains(h, "homelab inbox") {
		t.Errorf("message help does not mention homelab inbox:\n%s", h)
	}
}

// auto.switch, discover.homelab-how: the switch is found from the words a
// person uses for it.
func TestHowRoutesAutoAnswerSwitch(t *testing.T) {
	for _, task := range []string{
		"turn off auto-answer for agent messages",
		"stop inbox threads answering by themselves",
		"switch the agent inbox auto answer on",
	} {
		if got := topUse(task); got != "homelab inbox auto-answer [on|off]" {
			t.Errorf("homelab how %q: top hit %q, want homelab inbox auto-answer", task, got)
		}
	}
}
