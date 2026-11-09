package cmd

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"unicode"

	"github.com/spf13/cobra"
	"github.com/tmy7533018/mugen-ai/internal/history"
	"github.com/tmy7533018/mugen-ai/internal/provider"
	"github.com/tmy7533018/mugen-ai/internal/server"
	"github.com/tmy7533018/mugen-ai/internal/tools"
)

var chatCmd = &cobra.Command{
	Use:   "chat",
	Short: "Interactive chat in the terminal",
	RunE:  runChat,
}

var (
	chatModel  string
	chatSystem string
)

func init() {
	rootCmd.AddCommand(chatCmd)
	chatCmd.Flags().StringVarP(&chatModel, "model", "m", "", "model to use (overrides config)")
	chatCmd.Flags().StringVar(&chatSystem, "system", "", "System prompt (overrides config)")
}

func runChat(_ *cobra.Command, _ []string) error {
	// Only the daemon prunes: a running daemon may be serving a conversation this would delete.
	rt, err := loadRuntimeContext(chatModel, chatSystem, false)
	if err != nil {
		return err
	}
	defer rt.Store.Close()
	defer rt.MCP.Close()

	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 0, 64*1024), 4<<20)
	fmt.Printf("Chat with %s  (commands: exit, new)\n\n", rt.Model)

	for {
		fmt.Print("> ")
		if !scanner.Scan() {
			break
		}
		input := strings.TrimSpace(scanner.Text())
		if input == "" {
			continue
		}
		switch input {
		case "exit":
			return nil
		case "new", "clear":
			if _, err := rt.History.NewConversation(rt.Registry.Model(), false); err != nil {
				fmt.Fprintf(os.Stderr, "error: %v\n", err)
			} else {
				fmt.Println("Started a new conversation.")
			}
			continue
		}

		if restarted, err := rt.History.RestartIfGone(rt.Registry.Model(), false); err != nil {
			fmt.Fprintf(os.Stderr, "error: %v\n", err)
			continue
		} else if restarted {
			fmt.Println("That conversation was deleted elsewhere, so this starts a new one.")
		}

		userMsgID, err := rt.History.Add("user", input, rt.Registry.Model(), false)
		if err != nil {
			fmt.Fprintf(os.Stderr, "error: %v\n", err)
			continue
		}

		msgs := rt.History.Messages()
		providerName := rt.Registry.ProviderNameFor(context.Background(), rt.Registry.Model())
		// Must mirror the HTTP server's injections.
		if providerName != "ollama" {
			history.WithholdLocalResults(msgs)
		}
		if blk := rt.Tools.MemoryBlock(); blk != "" && len(msgs) > 0 && msgs[0].Role == "system" {
			msgs[0].Content += "\n\n" + blk
		}
		if rt.Cfg.Context.DesktopState && len(msgs) > 0 &&
			(rt.Cfg.Context.DesktopStateRemote || providerName == "ollama") {
			if blk := rt.Tools.DesktopContext(context.Background()); blk != "" {
				last := len(msgs) - 1
				msgs[last].Content = blk + "\n\n" + msgs[last].Content
			}
		}

		fullResponse, recs, err := runChatTurn(rt, scanner, msgs, input, providerName)
		fmt.Println()

		if err != nil {
			fmt.Fprintf(os.Stderr, "error: %v\n", err)
			// Dropping only the user message would leave two consecutive user turns.
			if fullResponse == "" && len(recs) == 0 {
				rt.History.RemoveMessage(rt.History.ConvID(), userMsgID)
			} else {
				_ = rt.History.AddAssistantTo(rt.History.ConvID(), history.MarkInterrupted(fullResponse), history.EncodeToolRecords(recs))
			}
			continue
		}

		_ = rt.History.AddAssistantTo(rt.History.ConvID(), fullResponse, history.EncodeToolRecords(recs))
	}

	if err := scanner.Err(); err != nil {
		return fmt.Errorf("read stdin: %w", err)
	}
	return nil
}

func runChatTurn(rt *runtimeContext, scanner *bufio.Scanner, msgs []provider.Message, userText, providerName string) (string, []history.ToolRecord, error) {
	const maxIterations = 5
	opts := provider.ChatOptions{Tools: server.ProviderTools(rt.Tools.List())}
	ctx := context.Background()
	gate := rt.Tools.ChatGate(userText)

	var fullResponse string
	var recs []history.ToolRecord
	for iteration := 0; iteration < maxIterations; iteration++ {
		var iterContent string
		var iterToolCalls []provider.ToolCall

		err := rt.Registry.Chat(ctx, msgs, opts, func(chunk provider.ChatChunk) error {
			fmt.Print(chunk.Content)
			iterContent += chunk.Content
			fullResponse += chunk.Content
			if chunk.Done {
				iterToolCalls = chunk.ToolCalls
			}
			return nil
		})
		if err != nil {
			return fullResponse, recs, err
		}
		if len(iterToolCalls) == 0 {
			return fullResponse, recs, nil
		}

		msgs = append(msgs, provider.Message{
			Role:      "assistant",
			Content:   iterContent,
			ToolCalls: iterToolCalls,
		})

		for _, tc := range iterToolCalls {
			var result, errText string
			if gate.Needs(tc.Name) && !cliConfirm(scanner, tc, rt.Tools.ConfirmTarget(tc.Name, tc.Arguments)) {
				result = "error: the user declined this action. Do not retry it; acknowledge their choice and move on."
				rt.Tools.Audit(tc.Name, tc.Arguments, result, nil)
			} else {
				res, callErr := rt.Tools.Call(ctx, tc.Name, tc.Arguments)
				result = tools.ResultPayload(res, callErr)
				if callErr != nil {
					errText = callErr.Error()
				}
				fmt.Printf("\n[tool %s]\n", tc.Name)
			}
			recs = append(recs, history.ToolRecord{ToolCall: tc, Result: result, Error: errText, Provider: providerName})
			msgs = append(msgs, provider.Message{
				Role:       "tool",
				ToolCallID: tc.ID,
				ToolName:   tc.Name,
				Content:    result,
			})
		}
	}
	return fullResponse, recs, fmt.Errorf("max tool iterations exceeded")
}

// EOF or anything but y is a denial, mirroring the server's deny-by-default.
func cliConfirm(scanner *bufio.Scanner, tc provider.ToolCall, target string) bool {
	args, _ := json.Marshal(tc.Arguments)
	fmt.Printf("\n[confirm] %s %s\n", tc.Name, args)
	if target != "" {
		fmt.Printf("  target: %s\n", strings.Map(func(r rune) rune {
			if unicode.IsControl(r) {
				return -1
			}
			return r
		}, target))
	}
	fmt.Print("approve? [y/N]: ")
	if !scanner.Scan() {
		return false
	}
	answer := strings.ToLower(strings.TrimSpace(scanner.Text()))
	return answer == "y" || answer == "yes"
}
