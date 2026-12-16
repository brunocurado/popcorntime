# Popcorn Time (fork do Bruno)

## Objetivo
App de Mac para ver filmes e séries por streaming de torrents, sem biblioteca em disco: Filmes (YTS + fontes extra) e Séries (Cinemeta), leitor nativo mpv, legendas PT, cache que fica entre sessões dentro de um limite.

## Estado (15-Dez-2026; instalada a `1e37dbf` desde 16-Dez 17:16)
- **Decisão do Bruno (15-Dez):** sair do Tauri para app nativa SwiftUI com Liquid Glass (guia `~/projects/liquid-glass-macos-guide.md`); marcar vistos à mão e favoritos; fonte que seca a meio → continuar noutra.
- **App nova:** `mac/` (SwiftUI) + `crates/popcorntime-engine` (o motor Rust atrás de uma porta local). Branch `nativo-swiftui`. Pacote: `mac/dist/Popcorn Time.app` (28 MB, bundle id `app.popcorntime.mac`), feito por `mac/build.sh`.
- **App antiga (Tauri):** retirada a 15-Dez por ordem do Bruno. A app instalada e os dados dela foram para o Lixo (a biblioteca já estava importada: 14 progressos, 1 em Ver depois). O código saiu do branch `nativo-swiftui` no mesmo dia: `apps/`, `packages/`, os crates `popcorntime-tauri`, `-tauri-splash`, `-session`, `-settings`, `-error` e `-graphql-client` (só o Tauri os usava), as ferramentas de JS (pnpm, turbo, biome), os workflows de TS/Storybook/publicação e `scripts/`. Continua inteiro no branch `feat/mpv-player` (local e no GitHub).
- Xcode não foi preciso: as Command Line Tools (Swift 6.4.4) compilam SwiftUI e `glassEffect`. Só falta o macro `@State`; a app usa `@Local` (`mac/Sources/PopcornTime/Support.swift`), que faz o mesmo.

## Como está feita a app nova
- `crates/popcorntime-engine`: binário que a app lança. `--cache <dir> --logs <dir>`, escreve `READY <porta> <token>`, responde a `POST /rpc/<comando>` em 127.0.0.1 (cabeçalho `x-pt-token`). Sai sozinho quando a app desaparece e apaga a cache do stream. Registo: `~/Library/Logs/app.popcorntime.mac/motor.<data>.log` (uma linha `rpc ok cmd=… ms=…` por comando).
- `mac/Sources/PopcornCore`: modelos, cliente do motor, escolha de fontes (`Pick`, portado de `pick.ts`), biblioteca (`Library`), regra de abandono de fonte (`StreamWatch`), leitura da biblioteca antiga (`LegacyImport`). Testes: `swift test` (27).
- `mac/Sources/CMpv`: o leitor mpv (libmpv por `dlopen`, camada OpenGL), vindo do `mpv_view.m`. As legendas são entregues ao mpv (`sub-add`, `sub-delay`), que as desenha no fotograma certo.
- `mac/Sources/PopcornTime`: a interface. Catálogos com barra em vidro (separadores, géneros, ordenar, pesquisa), páginas de filme e série, leitor com ilhas de vidro sobre o filme, Definições (⌘,).
- Biblioteca: `~/Library/Application Support/app.popcorntime.mac/library.json` (progresso, Ver depois, Favoritos, vistos à mão). No primeiro arranque traz a da app antiga (localStorage do WebKit), sem lhe mexer.
- Autoteste: `mac/tools/autoteste.sh ui|play …` corre a app numa pasta de dados à parte, sem vir para a frente, e devolve um relatório JSON e capturas.

## Medido a 15-Dez-2026

Uso real da app antiga (logs de 9 a 14-Dez):

| Comando | n | mediana (s) | p90 (s) | máx (s) |
|---|---|---|---|---|
| `episode_sources` | 12 | 2,19 | 11,31 | 15,50 |
| `stream_play` | 10 | 2,39 | 4,13 | 43,91 |
| `subtitle_sync` | 16 | 7,08 | 132 | 233 |
| `subtitles_list` | 10 | 0,79 | 0,99 | 1,56 |
| `yts_list_movies` | 5 | 0,80 | 0,84 | 0,96 |

- `subtitle_sync`: 16 chamadas, 6 erros, 8 sem conclusão, 2 aplicadas. `open_in_vlc`: 5 vezes em 10 reproduções.
- `PopcornTime.console.log` (tokio-console): 149,8 MB em 6 dias. O motor novo não o tem.

Arranque do stream (torrent Sintel, medianas de 3 rondas; `tools/auditoria/arranque_motor.py` lê pelo motor como um leitor):

| | Como estava (ficheiro inteiro pedido desde o início) | Agora (só as duas pontas no arranque) |
|---|---|---|
| Primeiros 64 KB / últimos 64 KB | 25 s (primeiros 512 KB, `primeiras_pecas.py` variante A) | 1,5 s / 1,8 s |
| Primeiros 4 MB | não medido | 5,3 s (20,8 s com cabeça de 2 MB em vez de 8) |
| Primeiros 32 MB, por ordem | não medido | 32 s |
| Maior espera entre dois blocos lidos | não medido | 7,2 s |
| Na app: do Play ao ficheiro aberto no mpv | 33 s | 6,8 s (1 corrida) |

- Causa (`tools/auditoria/quem_segura.py`): a peça por que o leitor espera tem 6 de 8 blocos feitos e 1 ou 2 pedidos a peers a 0–14 KB/s com 6 a 24 pedidos pendentes, enquanto outro peer envia 4 MB/s. O libtorrent só volta a pedir um bloco a outro peer quando esse não tem mais nada para pedir.
- Correção em `ltstream.py`: no arranque só as pontas do ficheiro são pedidas (8 MB à cabeça, 1 MB à cauda); quando chegam, ou ao fim de 30 s, abre o ficheiro inteiro com deadlines na janela de leitura, como antes.
- Depois do arranque os peers lentos ainda custavam esperas de 5 a 9 s (salto para os 30% do filme: 15 s até haver imagem). Seis tentativas sem ganho claro na internet; a causa apareceu no laboratório local e está em «Três causas encontradas», ponto 1.
- Num torrent real (episódio de 928 MB, peças de 8 MB) duas corridas de 70 s deram 32 a 64 MB e resultados demasiado dispersos para concluir. Com peças de 8 MB, o primeiro byte só chega com a peça 0 inteira.
- Erros meus pelo caminho, corrigidos: peças a irem para o ficheiro `.parts` (o leitor lia um ficheiro vazio, 47 s até abrir); torrent dado como «finished» com poucas peças pedidas (42 peers para 4), resolvido com `close_redundant_connections: false`.

Interface nova (capturas do autoteste, janela 1240×800): primeiro cartaz aos ~100 px (eram 300), 7 colunas, capas de 500×750. Barra do leitor: duas ilhas no topo e uma barra em baixo; peers, MB/s e motor no painel «i».

Teste de reprodução na app empacotada (Sintel, `mac/tools/autoteste.sh play`, 1 corrida): stream em 2,1 s, ficheiro aberto aos 6,8 s, a tocar aos 8,2 s; libtorrent, descodificação por hardware (videotoolbox); 14 legendas listadas com a impressão digital do ficheiro (`hashed: true`); legenda entregue ao mpv e desenhada por ele (captura), acerto manual aplicado (`sub-delay 0,5`); salto para os 266 s com imagem 15,1 s depois; pausa segura o relógio; posição guardada ao fechar (268,5 s); stream apagado. Nos primeiros 12 s o mpv contou 45 fotogramas largados com a janela atrás de outras: por ver com a janela à frente.

## Cache que fica, episódio seguinte, legendas guardadas (15-Dez, pedido do Bruno)
- **O que fica no Mac:** o que se está a ver e o episódio seguinte. Cada torrent na sua pasta em `~/Library/Caches/app.popcorntime.mac/kept/<hash>/`, com os metadados ao lado: reabre sem ninguém a quem pedir e o libtorrent encontra o que lá está. O registo de que título é cada um vive em `Application Support/…/cache.json`; as legendas em `…/legendas/`.
- **O que sai sozinho** (`CachePolicy`, testada): títulos vistos; fontes de que a app não tem registo; o que ficar um mês parado; acima do limite, o usado há mais tempo. O que está a tocar e o que está a ser adiantado nunca saem.
- **Definições:** espaço em uso, slider de 0 a 50 GB (por omissão 10; 0 = não guardar, como antes) e «Limpar cache».
- **Episódio seguinte:** começa a descarregar quando o atual está completo em disco; «seguinte» abre-o do disco.
- **Legendas:** a legenda escolhida, o acerto medido (só vale para o mesmo ficheiro) e o ajuste manual ficam com o filme.
- **Registo da app:** `~/Library/Logs/app.popcorntime.mac/app.<data>.log`, ao lado do do motor: cada fonte largada e porquê, cada ficheiro aberto, cada acerto de legendas.

Provado sem internet (`tools/auditoria/prova_app.py all`, 23 verificações, na app empacotada): um torrent servido em 127.0.0.1 (`enxame_local.py`) a velocidade escolhida, que se manda parar a pedido.
- Fechar a meio e voltar com o seed desligado: abre em 1,4 s, no mesmo segundo, com a mesma legenda e o mesmo ajuste; o seed enviou 0 bytes depois de parado.
- Fonte que seca a meio: a reserva entra 21 a 26 s depois (é o tempo da regra: 20 s sem bytes), no mesmo segundo.
- Episódio seguinte adiantado: abre em 1 s com o seed dele desligado; marcado o primeiro como visto, sai do disco e o segundo fica.

Três causas encontradas e corrigidas no mesmo dia:
1. **Esperas a meio do filme.** O libtorrent só entrega uma peça com deadline a um peer com menos de 2 s de pedidos em fila, e por omissão mantém cada peer ocupado com 3 s: nenhum peer ocupado servia, e a peça que o leitor esperava ficava ao acaso. Com `request_queue_time: 1`, num seed único a 1,5 MB/s (`prova_salto.py`, medianas): 4 MB depois de um salto em 4,5 s (eram 15,7 s), maior espera 0,6 s (eram 5,8 s). **Por confirmar num torrent real** (`arranque_motor.py`, com a linha livre).
2. **Fontes largadas no arranque.** A 15-Dez às 17:08 a app largou três fontes seguidas, cada uma ~27 s depois de arrancar (registo do motor: `stream_play` às 20:08:05, 20:08:32, 20:09:00 UTC, nova procura às 20:09:28). A regra de velocidade julgava o arranque, em que só as pontas do ficheiro são pedidas. Agora o arranque não é julgado e «lenta de mais» espera 60 s enquanto o filme não abriu. A causa exata daquela noite não ficou registada (a app ainda não tinha registo próprio): é a explicação mais provável, não um facto medido.
3. **Janela tapada.** Com a janela tapada ou minimizada o filme abrandava (3,6 s de filme em 6 s) e o som adiantava-se 2 s. A camada de vídeo passa a dizer ao mpv para saltar o fotograma quando não há desenho: 5,6 s em 6 s, som e imagem juntos.

## O episódio 3 visto pelo registo da app (15-Dez, 18:41)
Primeira noite com registo próprio (`app.2026-12-15.log`), Westworld S02E03:
- Stream em 1,75 s; **ficheiro aberto só aos 70,6 s**, com 76 MB descarregados. Sem trocas de fonte (às 17:08, na versão anterior, tinham sido três seguidas).
- Causa, lida no ficheiro guardado (`tools/auditoria/onde_esta_o_indice.py`): a fonte escolhida era um pack da série inteira (66 GB) com **peças de 32 MB**, e o mp4 tem o índice (moov, 2,22 MB) no fim. O leitor precisa de uma peça inteira em cada ponta: 64 MB antes do primeiro fotograma.
- Porque foi escolhida (`tools/auditoria/sonda_fontes.py`): para uma série de 2018 os torrents de episódio único estão mortos (3695 seeds publicados, fora do topo ao vivo); ao vivo mandam os packs, e o da série inteira tinha 186 seeds contra 56 do pack da temporada (peças de 8 MB).
- Correção: um pack de várias temporadas perde 3 pontos na escolha e um pack de temporada 1 (`Pick.seriesPackPenalty`, `seasonPackPenalty`, com teste que reproduz este caso). O motor passa a dizer o tamanho da peça e a app regista-o (`piece_kb`), para a próxima afinação ter dados. Num mp4 o arranque pede logo 4 MB do fim, contados do fim do ficheiro.
- Acerto de legendas: «já estavam certas» (desvio 0,25 s, confiança 3,71) em 67 s. O episódio 4 começou a ser adiantado aos 7 min, com o 3 completo em disco.

## Pedidos do Bruno a 15-Dez à noite (feitos, por instalar)
- **Fundo da ficha de filme:** o do catálogo tem 896 px (o «original» é o mesmo ficheiro). Passa a usar primeiro a imagem das fichas de série (metahub, 1920×1080, pelo id do IMDb), depois uma captura do filme (1280 px), e a do catálogo no fim.
- **Cinema indiano fora das listas:** pela língua do filme (hi, ta, te, ml, kn, bn, mr, pa, gu, or, as, bh), ligado por omissão, no menu de ordenar; uma pesquisa pelo nome continua a encontrar. Medido: 10 escondidos nos 173 mais recentes.
- **Aviso do motor de reserva** por baixo da barra, com o comando e botão de copiar.
- **Prateleira «Episódios novos»** nas séries: o que saiu desde a última vez que se viu cada série seguida (favoritos, Ver depois, vistas nos últimos 120 dias). Pôr uma série antiga em dia não traz nada para aqui.

## Medido depois de instalar (15-Dez, 19:55–20:05, linha livre, app do Bruno fechada)
`mac/tools/autoteste.sh episode tt0475784 Westworld 2 3 <segundos>`: o mesmo episódio que tinha levado 70,6 s, escolhido como um clique o escolhe, em fundo e com dados de teste. Tempos contados desde o clique (a procura de fontes leva ~4 s deles).

| Fonte | Peças | Ficheiro aberto (s) | MB até abrir |
|---|---|---|---|
| 1.ª escolha agora: pack da temporada, mp4 (59 seeds) | 8 MB | 39,6 · 20,5 · 12,0 | 14–16 |
| 2.ª: torrent só do episódio, mkv (43 seeds) | 8 MB | 13,7 · 14,6 | 7,6 |
| 3.ª: torrent só do episódio, mkv (26 seeds) | 16 MB | 15,7 | 25,1 |
| antes (pack da série inteira, 186 seeds) | 32 MB | 70,6 (uma noite real) | 76 |

- O pack da série inteira já não é escolhido. A imagem move-se ~1,3 s depois de o ficheiro abrir.
- Visto durante 60 s na 1.ª escolha: 0 paragens, 286 s adiantados no fim. Durante 20 s na 2.ª: 1 paragem de 1,5 s.
- Os torrents de episódio único também têm peças de 8 e 16 MB (não 1–2 MB como se supunha): o que os faz abrir mais depressa é o ficheiro começar no início de uma peça e o mkv pedir pouco do fim. Com 2–3 amostras por fonte a diferença para o pack da temporada não chega para mexer outra vez nas penalizações.

## O episódio 4 visto pelo registo da app (15-Dez, 20:57–22:16)
- **Abriu do disco em 1,26 s** (0 MB da rede): tinha sido adiantado durante o episódio 3, a app foi fechada e reinstalada pelo meio. É a prova em uso real do «episódio seguinte pronto» e da retoma a partir do disco num ficheiro de 1,1 GB. Sem trocas de fonte; ao fechar, o visto saiu do disco (`cache-tidy mb=1144`).
- **Legendas 79 s atrasadas, todas as oferecidas.** Começam com o resumo «Anteriormente em Westworld…» e o ficheiro (BluRay) não o tem. O acerto só procurava ±15 s: batia no limite (−14,8 s, confiança 1,7–2,8) e não aplicava nada. O Bruno viu o episódio com um .srt acertado à mão (−79,05 s, medido contra o som do ficheiro em três pontos).
  - Correção (`subsync.rs`): quando a procura de ±15 s não é clara, uma segunda de ±150 s, com fasquia mais alta (confiança ≥ 4,5) e só aceite fora dos ±15 s.
  - Medido no S02E05 real, que tem o mesmo problema (`tools/auditoria/prova_legenda.py tt0475784 Westworld 2 5 S02.1080p.BluRay.x265-RARBG`): quatro legendas (2 PT, 1 BR, 1 EN) dão −88,9 a −90,7 s com confiança 4,6–5,8 logo na 1.ª janela e 5,3–7,3 com duas; a legenda de outro episódio dá 2,2–2,3 e fica quieta. Na app, em fundo (`PT_SUBS=1 mac/tools/autoteste.sh episode … 2 5 30`): «legendas acertadas −89,2 s» nos primeiros 30 s, `sub-delay` do mpv a −89,24.
- **O episódio 5 não foi adiantado** (`fetch-ahead-failed why="that torrent is the one playing"`): num pack de temporada o episódio seguinte está no torrent que já toca, e o motor só trata um ficheiro por torrent.
  - Correção (`Pick.aheadOrder`, com teste): o adiantamento usa a melhor fonte que seja outro torrent e põe-na em primeiro para quando chegar a vez. Dois ficheiros no mesmo torrent (o mais limpo) fica por fazer: mexe no `ltstream.py`, no motor e na limpeza da cache, que apaga por torrent.
  - Por provar em uso real: só acontece com um episódio inteiro em disco. Ver `fetch-ahead … label=` no registo da próxima noite.

## O episódio 5 visto pelo registo da app (16-Dez, 15:59–17:03)
- **Provado em uso real:** o acerto de legendas com resumo (`subtitle-sync result=shifted offset_s=-89.24 confidence=5.49`), a troca de fonte (`leave-source` três vezes, depois uma procura nova) e o adiantamento a partir de outro torrent (`fetch-ahead title=ep:tt0475784:2:6 torrent=22e7b29f … 43 seeds`, com o RARBG `416d283a` a tocar; ficou em cache, 1,0 GB).
- **Dois defeitos, corrigidos em `db7251e` e instalados a 16-Dez 17:16 (versão `1e37dbf`; a anterior, `02eb950`, em `mac/dist/anterior/`):**
  1. As legendas mostraram o texto do resumo durante os 95 s que o acerto demorou. Agora, uma legenda que abre com «Anteriormente em…» (`Vtt.opensWithRecap`) fica escondida até à primeira medida, com teto de 180 s. Visto no S02E06 real (RARBG, em fundo): `subtitle-hold why="opens with a recap"` ao abrir, `subtitle-sync result=shifted offset_s=-37.53 confidence=7.06` e `subtitle-show why=shifted after_s=75.03`.
  2. O Play demorou 3 min 14 s: o motor respondeu aos 2,5 s só com três torrents de 3 a 6 seeds. Agora, se nenhuma das fontes a tocar tem 10 seeds ao vivo (`Pick.isThin`), a app pergunta outra vez com `patient: true` (o motor espera até 8 s) e volta a ordenar. Medido com `tools/auditoria/sonda_paciencia.py tt0475784 Westworld 2 5 4`: em 3 de 4 arranques a frio a resposta rápida (2,5 s) veio sem um dos sítios (84 fontes) e a paciente trouxe-os todos (88) em 2,9 a 5,0 s. O caminho inteiro na app visto com `PT_SECOND_LOOK=1` (`sources-second-look … took_s=9.56`): quando um sítio não responde, a segunda pergunta custa os 8 s inteiros.
- **Por ver em uso real:** as duas correções numa noite do Bruno (`subtitle-hold`/`subtitle-show` e, se a primeira resposta vier fraca, `sources-second-look` no registo).
- Baterias a 16-Dez: 57 testes Swift em 11 suites; `popcorntime-yts-client` 23; `prova_app.py all` tudo PASS (com `/opt/homebrew/bin/python3`, que é o que tem o libtorrent; o `python3` do pyenv não tem).

## Por fazer / por provar
Estado a 15-Dez, 22:55: instalada a `02eb950`; o branch `nativo-swiftui` está no fork (`origin`) até ao último commit. Nada a meio.
1. **Por provar em uso real**: a prateleira «Episódios novos» com um episódio verdadeiro; as duas correções de 16-Dez (ver a secção acima). Já provados em uso a 16-Dez: o acerto de legendas com resumo, a troca de fonte e o adiantamento a partir de outro torrent.
2. **Arranque de 12 a 40 s com peças de 8–16 MB:** é o tempo de chegarem uma ou duas peças inteiras. Ideia por medir: servir os blocos já chegados de uma peça ainda por verificar (`get_download_queue()` no `ltstream.py`). Mexe na parte mais delicada; não foi feita.
3. **Dois ficheiros do mesmo torrent** (adiantar o episódio seguinte dentro do pack que está a tocar): ver a secção do episódio 4.
4. **Esperas a meio do filme (5–9 s):** nos episódios 3 e 4 e nas medições de hoje não apareceram. Ler `~/Library/Logs/app.popcorntime.mac/app.<data>.log` se voltarem.
5. **O Bruno ver:** o fundo novo dos filmes e a lista sem cinema indiano.

## Como retomar sem contexto
- Compilar e instalar: `mac/build.sh --install` (com a app fechada). Instalada: `02eb950`; a anterior (`db810a3`) está em `mac/dist/anterior/`.
- Testes: `cd mac && swift test`; `cargo test --workspace`; `tools/auditoria/prova_cache.py`; `tools/auditoria/prova_app.py all` (enxame local, sem internet).
- Um episódio real em fundo: `mac/tools/autoteste.sh episode <imdb> <série> <t> <e> <segundos>` (`PT_SOURCE=2` começa na 2.ª escolha). Não correr com a app do Bruno a fazer stream.
- Registos da app: `~/Library/Logs/app.popcorntime.mac/app.<data>.log` (uma linha por acontecimento: `play`, `stream … piece_kb`, `file-open after_s`, `leave-source`, `fetch-ahead`, `cache-tidy`) e `motor.<data>.log`.

## Limites
- Um separador por catálogo: Filmes e Séries. Sem contas, onboarding nem região.
- Áudio original com legendas, nunca dobragens. Ficheiros pequenos (episódio ≈ 1 GB). A cache fica entre sessões, dentro do limite das Definições (decisão do Bruno a 15-Dez; antes era apagada no fim).
- Nunca medir a rede enquanto ele está a ver um filme. Os testes em `enxame_local.py` não saem de 127.0.0.1 e podem correr a qualquer hora.
- Liquid Glass é o motor da Apple (`glassEffect`, `NSVisualEffectView`), nunca imitação.
