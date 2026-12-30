---
impacto: nada_mudou
secao: corrigido
titulo: Um envio agendado demorado não vira duas mensagens
---

Quando o envio de uma mensagem agendada demora, outra rodada já não toma a ocorrência enquanto a trava está sendo renovada. Se a trava foi assumida durante a preparação, a rodada antiga para sem apagar o desfecho mais novo nem iniciar outro envio.
