defmodule KittAgent.Requests do
  alias KittAgent.Requests.OpenRouter
  alias KittAgent.Requests.OpenAITTS

  alias KittAgent.Datasets.{Kitt, Content}

  def list_models(), do: OpenRouter.list_models()
  def talk(%Kitt{} = k, t, opts \\ []), do: OpenRouter.talk(k, t, opts)
  def summary(%Kitt{} = k, [_ | _] = e), do: OpenRouter.summary(k, e)

  def process_tts(%Content{} = c, %Kitt{} = k, opts \\ []) do
    OpenAITTS.process(c, k, opts)
  end
end
