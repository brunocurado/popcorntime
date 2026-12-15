# Popcorn Time (fork do Bruno)

## Objetivo
App de Mac para ver filmes e séries por streaming de torrents, sem biblioteca em disco: Filmes (YTS + fontes extra) e Séries (Cinemeta), leitor nativo mpv, legendas PT, cache apagada no fim.

## Estado (15-Dez-2026)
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
- **Não resolvido:** depois do arranque os mesmos peers lentos ainda custam esperas de 5 a 9 s (salto para os 30% do filme: 15 s até haver imagem). Testado sem ganho claro (3 rondas cada, intervalos sobrepostos): pedir só a janela do leitor (2 e 8 MB, com e sem deadlines), deadlines, `sequential_download`, tempos de espera curtos, desligar o peer lento que segura a peça (`quem_segura.py kick=true`: 2 de 3 rondas melhores, 1 igual).
- Num torrent real (episódio de 928 MB, peças de 8 MB) duas corridas de 70 s deram 32 a 64 MB e resultados demasiado dispersos para concluir. Com peças de 8 MB, o primeiro byte só chega com a peça 0 inteira.
- Erros meus pelo caminho, corrigidos: peças a irem para o ficheiro `.parts` (o leitor lia um ficheiro vazio, 47 s até abrir); torrent dado como «finished» com poucas peças pedidas (42 peers para 4), resolvido com `close_redundant_connections: false`.

Interface nova (capturas do autoteste, janela 1240×800): primeiro cartaz aos ~100 px (eram 300), 7 colunas, capas de 500×750. Barra do leitor: duas ilhas no topo e uma barra em baixo; peers, MB/s e motor no painel «i».

Teste de reprodução na app empacotada (Sintel, `mac/tools/autoteste.sh play`, 1 corrida): stream em 2,1 s, ficheiro aberto aos 6,8 s, a tocar aos 8,2 s; libtorrent, descodificação por hardware (videotoolbox); 14 legendas listadas com a impressão digital do ficheiro (`hashed: true`); legenda entregue ao mpv e desenhada por ele (captura), acerto manual aplicado (`sub-delay 0,5`); salto para os 266 s com imagem 15,1 s depois; pausa segura o relógio; posição guardada ao fechar (268,5 s); stream apagado. Nos primeiros 12 s o mpv contou 45 fotogramas largados com a janela atrás de outras: por ver com a janela à frente.

## Por fazer / por provar
1. **O Bruno ver a app:** vidro sobre o filme, legendas do mpv (tamanho, posição), fluidez, arrastar a janela pela barra do leitor (`WindowDragGesture`, por provar com rato real). Abrir sem instalar: `open "mac/dist/Popcorn Time.app"`.
2. **Fonte que seca a meio** (pedido do Bruno, 15-Dez): a regra (`StreamWatch`) passa nos testes e a troca para outra fonte no mesmo segundo está escrita; falta um teste ao vivo.
3. **Continuar por cima do que já desceu** (pedido do Bruno, 15-Dez): só é possível com outro torrent que tenha o mesmo ficheiro byte a byte. Medido a 15-Dez em 8 episódios (484 fontes): a fonte do topo tinha uma gémea (mesmo nome de ficheiro e mesmo tamanho, outro hash) em 0 de 8; em toda a lista, 4 pares. A medida conta por baixo: metade das fontes não diz o nome do ficheiro antes de se ir buscar o torrent, e o tamanho vem arredondado. Não construído; decidir com o Bruno. O que já existe: voltar a pedir peers ao mesmo torrent (aí aproveita tudo).
4. Esperas de 5 a 9 s depois do arranque (ver «Não resolvido» acima).
5. Instalada a 15-Dez em `/Applications/Popcorn Time.app` (versão `c013021`) e validada pelo Bruno; a antiga e o código dela saíram. Ficaram por rever, por serem documentos da comunidade do projeto de origem: `CONTRIBUTING.md` (ainda fala de `pnpm translate`) e a captura do `README.md` (é da app antiga).
6. Push do branch para o fork (`origin`).

## Limites
- Um separador por catálogo: Filmes e Séries. Sem contas, onboarding nem região.
- Áudio original com legendas, nunca dobragens. Ficheiros pequenos (episódio ≈ 1 GB), cache apagada no fim.
- Nunca medir a rede enquanto ele está a ver um filme (`pgrep -f "Popcorn Time"` antes de qualquer teste de stream).
- Liquid Glass é o motor da Apple (`glassEffect`, `NSVisualEffectView`), nunca imitação.
