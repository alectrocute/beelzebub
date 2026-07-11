package plugins

import (
	"fmt"

	"github.com/beelzebub-labs/beelzebub/v3/internal/parser"
)

type LLMPluginValidator struct{}

func (v *LLMPluginValidator) Name() string {
	return LLMPluginName
}

func (v *LLMPluginValidator) Validate(config parser.BeelzebubServiceConfiguration) []parser.ValidationIssue {
	if !usesPlugin(config, LLMPluginName) {
		return nil
	}

	var issues []parser.ValidationIssue

	switch config.Plugin.LLMProvider {
	case "ollama", "openai", "openrouter":
	case "":
		issues = append(issues, parser.ValidationIssue{
			Level:   parser.LevelError,
			Message: "plugin LLMHoneypot requires llmProvider (valid: ollama, openai, openrouter)",
		})
	default:
		issues = append(issues, parser.ValidationIssue{
			Level:   parser.LevelError,
			Message: fmt.Sprintf("invalid llmProvider %q, valid: ollama, openai, openrouter", config.Plugin.LLMProvider),
		})
	}

	if config.Plugin.LLMModel == "" && config.Plugin.LLMProvider != "openrouter" {
		issues = append(issues, parser.ValidationIssue{
			Level:   parser.LevelError,
			Message: "plugin LLMHoneypot requires llmModel",
		})
	}

	if config.Plugin.LLMProvider == "openai" && config.Plugin.OpenAISecretKey == "" {
		issues = append(issues, parser.ValidationIssue{
			Level:   parser.LevelWarning,
			Message: "openAISecretKey is empty for openai provider, set OPEN_AI_SECRET_KEY env var at runtime or openAISecretKey in config",
		})
	}

	if config.Plugin.LLMProvider == "openrouter" && config.Plugin.OpenRouterSecretKey == "" {
		issues = append(issues, parser.ValidationIssue{
			Level:   parser.LevelWarning,
			Message: "openRouterSecretKey is empty for openrouter provider, set OPENROUTER_API_KEY env var at runtime or openRouterSecretKey in config",
		})
	}

	return issues
}

func usesPlugin(config parser.BeelzebubServiceConfiguration, pluginName string) bool {
	for _, cmd := range config.Commands {
		if cmd.Plugin == pluginName {
			return true
		}
	}
	if config.FallbackCommand.Plugin == pluginName {
		return true
	}
	return false
}

func init() {
	parser.RegisterServiceValidator(&LLMPluginValidator{})
}
