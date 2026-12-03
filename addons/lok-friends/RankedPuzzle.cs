using System;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using UnityEngine;
using Random = System.Random;

namespace LokFriends
{
    internal static class RankedPuzzle
    {
        private const string AllowedLetters = "ADHIJKLMOPQRSTUVZ";
        private const string NeutralLetters = "DHIJMPQRSUVZ";
        // Native seeds checked again by the same search if selection uses up its budget.
        private static readonly int[] OpeningSeeds = { 1, 4, 5, 7, 10, 11, 19, 26 };
        private static readonly int[] ChainSeeds = { 9, 30, 39, 40, 61, 74, 80, 122 };

        public static GenLevel Generate(int slot, int seed)
        {
            var random = new Random(seed);
            UnityEngine.Random.State previous = UnityEngine.Random.state;
            try
            {
                int candidateBudget = slot == 1 ? 36 : 28;
                for (int attempt = 0; attempt < candidateBudget; attempt++)
                {
                    GenLevel level;
                    if (TryCandidate(slot, random.Next(), out level))
                        return level;
                }

                int[] fallback = slot == 1 ? OpeningSeeds : ChainSeeds;
                int start = random.Next(fallback.Length);
                for (int offset = 0; offset < fallback.Length; offset++)
                {
                    GenLevel level;
                    if (TryCandidate(slot, fallback[(start + offset) % fallback.Length], out level))
                        return level;
                }
            }
            finally
            {
                UnityEngine.Random.state = previous;
            }
            throw new InvalidOperationException("No admissible custom puzzle could be generated.");
        }

        private static bool TryCandidate(int slot, int seed, out GenLevel level)
        {
            level = NativeLayout.Build(slot, seed);
            if (level == null)
                return false;

            GenLevelBoard board = level.GetLastBoard();
            int width = board.maxx - board.minx + 1;
            int height = board.maxy - board.miny + 1;
            if (Math.Min(width, height) < (slot == 1 ? 4 : 5) || Math.Max(width, height) > 15 ||
                board.tiles.Count < (slot == 1 ? 22 : 29) || board.tiles.Count > 63)
                return false;

            // This alphabet excludes wildcards, arrows and every power except
            // LOK, TLAK and TA. LOLO and OLKO need at least two O tiles.
            int oCount = 0;
            foreach (GenLevelTile tile in board.tiles)
            {
                if (tile.value.Length != 1 || AllowedLetters.IndexOf(tile.value[0]) < 0 ||
                    (tile.value[0] == 'O' && ++oCount > 1))
                    return false;
            }
            return new BoardSearch(board).Accepts(slot);
        }

        // These are the individual native reverse placement operations. The
        // daily generator and its configuration for slot 2 stay independent.
        private static class NativeLayout
        {
            private static readonly Func<GenLevel, int, bool, bool, GenLevel> AddLok =
                Bind<Func<GenLevel, int, bool, bool, GenLevel>>("AddLOK");
            private static readonly Func<GenLevel, int, bool, GenLevel> AddTlak =
                Bind<Func<GenLevel, int, bool, GenLevel>>("AddTLAK");
            private static readonly Func<GenLevel, bool, int, bool, bool, GenLevel> AddTa =
                Bind<Func<GenLevel, bool, int, bool, bool, GenLevel>>("AddTA");
            private static readonly Func<GenLevel, GenLevel> Rotate =
                Bind<Func<GenLevel, GenLevel>>("RandomRotateFlip");

            private static T Bind<T>(string name) where T : class
            {
                MethodInfo placement = typeof(LOKGenerator).GetMethod(name,
                    BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic);
                return (T)(object)Delegate.CreateDelegate(typeof(T), placement);
            }

            public static GenLevel Build(int slot, int seed)
            {
                var random = new Random(seed);
                int turns = (slot == 1 ? 7 : 9) + random.Next(2);
                var words = Enumerable.Repeat("TA", turns).ToArray();
                words[1] = "LOK";
                for (int i = 0; i < (slot == 1 ? 2 : 3); i++)
                    words[2 + i] = "TLAK";
                for (int i = turns - 1; i > 1; i--)
                {
                    int other = random.Next(1, i + 1);
                    string word = words[i];
                    words[i] = words[other];
                    words[other] = word;
                }

                UnityEngine.Random.InitState(seed);
                var level = new GenLevel();
                for (int step = 1; step <= turns; step++)
                {
                    string word = words[step - 1];
                    try
                    {
                        if (word == "TA")
                            level = AddTa(level, false, step, false, false);
                        else if (word == "TLAK")
                            level = AddTlak(level, step, false);
                        else
                            level = AddLok(level, step, false, false);
                        level = Rotate(level);
                    }
                    catch (ArgumentException)
                    {
                        return null;
                    }
                    catch (InvalidOperationException)
                    {
                        return null;
                    }
                    level.steps.Add(word);
                }

                List<GenLevelTile> tiles = level.GetLastBoard().tiles;
                int lokStep = Array.IndexOf(words, "LOK") + 1;
                GenLevelTile lokO = tiles.First(tile => tile.value == "O" && tile.solveTime == lokStep);
                char[] unused = NeutralLetters.Where(letter =>
                    tiles.All(tile => tile.value != letter.ToString())).ToArray();
                int nextUnused = 0;
                // Reserve O for the planned LOK and give blank targets and
                // extra O targets isolated letters. Preserve any W group.
                if (tiles.Any(tile => tile.value == "W"))
                {
                    if (nextUnused == unused.Length)
                        return null;
                    string replacement = unused[nextUnused++].ToString();
                    foreach (GenLevelTile tile in tiles.Where(tile => tile.value == "W"))
                        tile.value = replacement;
                }
                foreach (GenLevelTile tile in tiles.Where(tile =>
                    tile.value == "#" || (tile.value == "O" && tile != lokO)))
                {
                    if (nextUnused == unused.Length)
                        return null;
                    tile.value = unused[nextUnused++].ToString();
                }
                return level;
            }
        }

        private sealed class BoardSearch
        {
            private const int Impossible = int.MaxValue;
            private const int StateBudget = 16000;
            private static readonly string[] Words = { "LOK", "TLAK", "TA" };
            private static readonly Vector2Int[] Directions = {
                Vector2Int.right, Vector2Int.up, Vector2Int.left, Vector2Int.down
            };

            private readonly GenLevelTile[] tiles;
            private readonly int[,] neighbours;
            private readonly ulong[] letterMasks = new ulong[26];
            private readonly ulong fullBoard;
            private readonly HashSet<ulong> openingWords = new HashSet<ulong>();
            private readonly Dictionary<ulong, Solution> solutions = new Dictionary<ulong, Solution>();
            private bool exhausted;

            private struct Move
            {
                public readonly ulong Word;
                public readonly ulong Remaining;
                public readonly int Power;

                public Move(ulong word, ulong remaining, int power)
                {
                    Word = word;
                    Remaining = remaining;
                    Power = power;
                }
            }

            private struct Solution
            {
                public int Turns;
                public int HiddenWords;
                public int Decisions;
                public int Longest;
                public int SinglePowers;
            }

            public BoardSearch(GenLevelBoard board)
            {
                tiles = board.tiles.ToArray();
                neighbours = new int[tiles.Length, Directions.Length];
                fullBoard = (1UL << tiles.Length) - 1;

                var positions = new Dictionary<Vector2Int, int>();
                for (int i = 0; i < tiles.Length; i++)
                {
                    positions.Add(tiles[i].pos, i);
                    letterMasks[tiles[i].value[0] - 'A'] |= Bit(i);
                }

                for (int i = 0; i < tiles.Length; i++)
                {
                    for (int d = 0; d < Directions.Length; d++)
                    {
                        int neighbour = -1;
                        Vector2Int position = tiles[i].pos + Directions[d];
                        while (position.x >= board.minx && position.x <= board.maxx &&
                            position.y >= board.miny && position.y <= board.maxy)
                        {
                            if (positions.TryGetValue(position, out neighbour))
                                break;
                            neighbour = -1;
                            position += Directions[d];
                        }
                        neighbours[i, d] = neighbour;
                    }
                }
            }

            public bool Accepts(int slot)
            {
                foreach (Move move in Moves(fullBoard))
                    openingWords.Add(move.Word);

                Solution best = Solve(fullBoard);
                return !exhausted && best.Turns != Impossible && best.Turns >= (slot == 1 ? 7 : 9) &&
                    best.Decisions >= (slot == 1 ? 3 : 5) && best.HiddenWords >= (slot == 1 ? 3 : 5) &&
                    best.SinglePowers == 0;
            }

            private Solution Solve(ulong remaining)
            {
                if (remaining == 0)
                    return new Solution { SinglePowers = 7 };

                Solution known;
                if (solutions.TryGetValue(remaining, out known))
                    return known;

                var best = new Solution { Turns = Impossible };
                if (exhausted || solutions.Count >= StateBudget)
                {
                    exhausted = true;
                    return best;
                }
                // Every move removes letters, so no recursion can return to
                // this state. Reserve its budget before exploring children.
                solutions.Add(remaining, best);
                if (!EnoughTargets(remaining))
                {
                    best.Longest = Moves(remaining).Any() ? 1 : 0;
                    solutions[remaining] = best;
                    return best;
                }
                int longestDeadEnd = 0;
                int slowestWin = 0;
                foreach (Move move in Moves(remaining))
                {
                    Solution next = Solve(move.Remaining);
                    if (exhausted)
                        break;
                    best.Longest = Math.Max(best.Longest, next.Longest + 1);
                    if (next.Turns == Impossible)
                    {
                        longestDeadEnd = Math.Max(longestDeadEnd, next.Longest);
                        continue;
                    }

                    int turns = next.Turns + 1;
                    slowestWin = Math.Max(slowestWin, turns);
                    int hidden = next.HiddenWords + (openingWords.Contains(move.Word) ? 0 : 1);
                    int singlePowers = next.SinglePowers & move.Power;
                    if (turns < best.Turns)
                    {
                        best.Turns = turns;
                        best.HiddenWords = hidden;
                        best.Decisions = next.Decisions;
                        best.SinglePowers = singlePowers;
                    }
                    else if (turns == best.Turns)
                    {
                        best.HiddenWords = Math.Min(best.HiddenWords, hidden);
                        best.Decisions = Math.Min(best.Decisions, next.Decisions);
                        best.SinglePowers |= singlePowers;
                    }
                }
                // Count decisions before the last two moves, with plausible
                // wrong branches that continue or cost at least two moves.
                if (best.Turns != Impossible && best.Turns >= 3 &&
                    (longestDeadEnd > 0 || slowestWin - best.Turns >= 2))
                    best.Decisions++;
                solutions[remaining] = best;
                return best;
            }

            private bool EnoughTargets(ulong remaining)
            {
                int pairedTa = Math.Min(Count(remaining & letterMasks['T' - 'A']),
                    Count(remaining & letterMasks['A' - 'A']));
                int pairedLk = Math.Min(Count(remaining & letterMasks['L' - 'A']),
                    Count(remaining & letterMasks['K' - 'A']));
                int lok = Count(remaining & letterMasks['O' - 'A']);
                // Each neutral letter needs a target effect. A TA pair gives
                // one, a TLAK spends an L/K pair for one extra and a LOK
                // spends a separate L/K pair for one. Ignore geometry here.
                int available = pairedTa + Math.Min(pairedLk, pairedTa + lok);
                foreach (char letter in NeutralLetters)
                {
                    if ((remaining & letterMasks[letter - 'A']) != 0 && --available < 0)
                        return false;
                }
                return true;
            }

            private static int Count(ulong mask)
            {
                int total = 0;
                while (mask != 0)
                {
                    mask &= mask - 1;
                    total++;
                }
                return total;
            }

            private IEnumerable<Move> Moves(ulong remaining)
            {
                for (int i = 0; i < tiles.Length; i++)
                {
                    if ((remaining & Bit(i)) == 0)
                        continue;
                    for (int power = 0; power < Words.Length; power++)
                    {
                        string word = Words[power];
                        if (tiles[i].value[0] != word[0])
                            continue;
                        for (int d = 0; d < Directions.Length; d++)
                        {
                            ulong spell = ReadWord(word, remaining, i, d);
                            if (spell == 0)
                                continue;
                            ulong targets = remaining & ~spell;
                            if (targets == 0)
                                yield return new Move(spell, 0, 1 << power);
                            else
                            {
                                foreach (ulong afterEffect in ApplyPower(word, targets))
                                    yield return new Move(spell, afterEffect, 1 << power);
                            }
                        }
                    }
                }
            }

            private ulong ReadWord(string word, ulong remaining, int index, int direction)
            {
                ulong result = Bit(index);
                for (int letter = 1; letter < word.Length; letter++)
                {
                    index = Next(index, direction, remaining);
                    if (index < 0 || tiles[index].value[0] != word[letter])
                        return 0;
                    result |= Bit(index);
                }
                return result;
            }

            private IEnumerable<ulong> ApplyPower(string word, ulong targets)
            {
                if (word == "TA")
                {
                    foreach (ulong mask in letterMasks)
                    {
                        if ((targets & mask) != 0)
                            yield return targets & ~mask;
                    }
                    yield break;
                }

                for (int i = 0; i < tiles.Length; i++)
                {
                    ulong first = Bit(i);
                    if ((targets & first) == 0)
                        continue;
                    if (word == "LOK")
                    {
                        yield return targets & ~first;
                        continue;
                    }
                    // Visit each pair once by looking right and up.
                    for (int d = 0; d < 2; d++)
                    {
                        int second = Next(i, d, targets);
                        if (second >= 0)
                            yield return targets & ~(first | Bit(second));
                    }
                }
            }

            private int Next(int index, int direction, ulong remaining)
            {
                int next = neighbours[index, direction];
                while (next >= 0 && (remaining & Bit(next)) == 0)
                    next = neighbours[next, direction];
                return next;
            }

            private static ulong Bit(int index)
            {
                return 1UL << index;
            }
        }
    }
}
