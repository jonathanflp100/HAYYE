# App PWA — Fase 4 (Assistente e HAYYE Care)

Cole no MESMO app, um prompt por vez.

## 4a — Assistente HAYYE

```text
Crie a tela Assistente HAYYE (chat).
- Cabeçalho com foto da Dra. Maryanne e o rótulo fixo "Assistente virtual (IA) — não é a Dra. Maryanne ao vivo".
- Chips de perguntas rápidas: Quais são os benefícios dos produtos?, Como melhorar meu sono?, Receitas saudáveis.
- Entrada por texto e por áudio (MediaRecorder); resposta escrita com botão Ouvir (speechSynthesis em pt-BR).
- Enviar cada mensagem para a Edge Function 'assistant-chat' com { conversation_id, message } e exibir a resposta e as fontes (sources[]) devolvidas. Enquanto a função não existir, usar @google/genai (modelo gemini-2.5-flash) direto, somente para protótipo, com o system prompt abaixo.
- Salvar conversa em conversations e messages (role 'user'|'assistant', content, sources jsonb).
- Botão Falar com a equipe: abre o HAYYE Care.
SYSTEM PROMPT: "Você é a assistente virtual da HAYYE, baseada nos materiais autorizados da Dra. Maryanne. Diga que é uma IA se perguntarem. Responda só com base nos materiais fornecidos; se não houver informação, diga que não sabe e ofereça falar com a equipe. Nunca diagnostique, nunca prescreva medicamentos, nunca recomende parar tratamento, nunca indique desparasitação, limpeza hepática, detox ou dietas restritivas. Não invente composição ou benefícios de produtos. Para dúvidas clínicas individuais, encaminhe para avaliação profissional. Sinais de urgência: oriente procurar o SAMU (192) ou pronto-socorro."
```

## 4b — HAYYE Care (consultas)

```text
Crie o módulo HAYYE Care.
- Lista de care_professionals (active = true): foto, nome, especialidade, credenciais (conselho/registro), nota, modalidades ('online','presencial').
- Perfil do profissional com bio e botão Agendar.
- Próximos horários: care_slots livres (is_booked = false, starts_at > agora) em chips por dia, como no mockup (Qui 24, Sex 25...).
- Agendar chama RPC book_appointment(p_slot_id, p_mode, p_reason, p_share_health_data). Opção de compartilhar o questionário com o profissional (checkbox de consentimento share_health_data).
- "Minhas consultas" de appointments: status ('solicitada','confirmada','cancelada','realizada'), botões Cancelar e Reagendar (RPC cancel_appointment(p_id)).
- Aviso fixo: "Em caso de urgência, não aguarde agendamento: ligue 192 ou procure um pronto-socorro."
- Nenhum convite para consulta pode ser insistente: sempre botão Agora não.
```
